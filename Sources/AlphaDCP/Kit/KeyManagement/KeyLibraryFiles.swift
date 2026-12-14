import Foundation

// MARK: - The address book on disk, one file per record
//
//   <root>/KeyLibrary.format        {"formatVersion": 2}
//   <root>/Sites/<uuid>.json        one KeySite each, devices inline
//   <root>/Folders/<uuid>.json
//   <root>/DKDMs/<uuid>.json        a ReceivedDKDM; the DKDM files themselves
//                                   sit beside them as <hash>.xml
//   <root>/History/<uuid>.json      an IssuedKeyRecord
//   <root>/Tombstones/<uuid>.json   what was deleted, when, and where
//   <root>/Certificates/<hex>.pem   named by thumbprint, never rewritten
//   <root>/Unreadable/              files that could not be decoded
//   <root>/Conflicts/               versions that lost to one made at the same
//                                   time at another station, kept for a person
//
// One JSON file for the whole library was fine on one Mac. Shared between
// stations through a NAS or a Dropbox folder it is the worst possible shape:
// two stations adding two different cinemas both rewrite the same file, and
// the sync client keeps one and calls the other a conflicted copy — forty
// cinemas against forty-one, and somebody's edit is gone. With one file per
// record, two stations editing two cinemas never touch the same file, and two
// stations editing the SAME cinema produce two versions of one small record,
// which the stamps every record carries can decide between.
//
// Nothing here is tied to the main actor. The store calls it on the main
// actor; the shared-library sync calls it from a background task, against the
// same local folder. `withLock` is what keeps the two from interleaving.

/// Which of the four record kinds a file holds.
public enum KeyLibraryRecordType: String, Codable, CaseIterable, Sendable {
    case site, folder, dkdm, history

    public var directoryName: String {
        switch self {
        case .site: return "Sites"
        case .folder: return "Folders"
        case .dkdm: return "DKDMs"
        case .history: return "History"
        }
    }
}

/// A record that was deleted.
///
/// Removing a file is not something a replica can be told about: to the next
/// station, a missing file looks exactly like a record it has and the other
/// side has not seen yet, and it would copy it straight back. So a deletion
/// leaves this behind, and it outweighs every version of the record older
/// than itself — but not one edited after it, which brings the record back.
public struct KeyLibraryTombstone: Codable, Equatable, Sendable {
    public var id: UUID
    /// Nil for a kind of record a later version added; the id is what
    /// matters, since ids are unique across kinds.
    public var type: KeyLibraryRecordType?
    public var deletedAt: Date
    public var deletedBy: String
    /// The versions the deletion was made after seeing: the deleted
    /// version's own `seen`, and that version. Nil when not known — a
    /// tombstone written before this was recorded — and then the deletion
    /// is taken to have seen every version older than itself.
    ///
    /// A deletion only outweighs what its author saw. Station B importing
    /// three projectors into a cinema a few seconds before station A, which
    /// had not pulled them yet, deletes it, is two things done at once; the
    /// later time alone would erase B's projectors at every station.
    public var seen: [String: Date]?

    public init(id: UUID, type: KeyLibraryRecordType?, deletedAt: Date, deletedBy: String,
                seen: [String: Date]? = nil) {
        self.id = id
        self.type = type
        self.deletedAt = deletedAt
        self.deletedBy = deletedBy
        self.seen = seen
    }

    /// Whether the version stamped `at` by `by` was seen by the deletion.
    public func covers(at: Date, by: String) -> Bool {
        guard let seen else { return at <= deletedAt }
        return KeyLibraryVersions.covers(seen, at: at, by: by)
    }

    // A tombstone written by a later version must still be read — an older
    // station that set it aside as unreadable would move it out of the
    // shared folder, and the record it buried would come back everywhere.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        type = try? c.decodeIfPresent(KeyLibraryRecordType.self, forKey: .type)
        deletedAt = try c.decode(Date.self, forKey: .deletedAt)
        deletedBy = (try? c.decodeIfPresent(String.self, forKey: .deletedBy)) ?? ""
        seen = try? c.decodeIfPresent([String: Date].self, forKey: .seen)
    }
}

/// A file a record cannot do without: a device's certificate, a received
/// DKDM's XML. Both are named by their content, so a copy is never stale.
struct KeyLibraryContentFile: Hashable, Sendable {
    var directory: String
    var name: String
}

/// One record, named without its contents: what a sync changed.
public struct KeyLibraryRecordRef: Hashable, Sendable {
    public var type: KeyLibraryRecordType
    public var id: UUID

    public init(_ type: KeyLibraryRecordType, _ id: UUID) {
        self.type = type
        self.id = id
    }
}

/// The four record types as the files layer sees them.
protocol KeyLibraryStoredRecord: KeyLibraryRecord, Codable, Sendable {
    static var recordType: KeyLibraryRecordType { get }
    var contentFiles: [KeyLibraryContentFile] { get }
    /// Two versions made at the same time at two stations, as one, when the
    /// record can say how — nil when the newer simply stands.
    /// `thumbprintsElsewhere` are the certificates other sites of the
    /// library hold.
    static func merging(_ winner: Self, _ loser: Self, thumbprintsElsewhere: Set<String>) -> Self?
}

extension KeyLibraryStoredRecord {
    static func merging(_ winner: Self, _ loser: Self, thumbprintsElsewhere: Set<String>) -> Self? { nil }

    /// Throws when a file the record names is not a plain file name of the
    /// right kind (see `KeyLibraryFiles.isSafeContentFileName`).
    func checkContentFileNames() throws {
        for file in contentFiles where !KeyLibraryFiles.isSafeContentFileName(file.name, in: file.directory) {
            throw KeyLibraryFiles.UnsafeFileName(name: file.name)
        }
    }
}

extension KeySite: KeyLibraryStoredRecord {
    static var recordType: KeyLibraryRecordType { .site }
    var thumbprints: [String] { devices.map(\.certificate.thumbprint) }
    var contentFiles: [KeyLibraryContentFile] {
        devices.map { KeyLibraryContentFile(directory: KeyLibraryFiles.certificatesDirectoryName,
                                            name: $0.certificateFile) }
    }

    /// The winner, with every screen the losing version had and it lacks.
    ///
    /// Screens live inside the site's record, and the editor saves on every
    /// keystroke: one station importing three projectors while another types
    /// in the notes is two versions of one record, and keeping only the
    /// newer would drop three certificates without a word. A screen added on
    /// either side survives. The price is the other way round — a screen
    /// removed on one side while the other edited the site comes back, to be
    /// removed again — which is visible and harmless, where a lost projector
    /// is a KDM nobody can issue.
    ///
    /// Except when the screen was MOVED: one station moves a projector to
    /// another site while the other types into this one. The certificate is
    /// then in `thumbprintsElsewhere`, and bringing it back here would leave
    /// one projector in two sites — two KDMs issued for it, and removing it
    /// from one leaving it in the other, with nothing on screen to say so.
    /// So a screen another site holds is never added back, and one the losing
    /// version had moved away is taken out of the winner too.
    static func merging(_ winner: KeySite, _ loser: KeySite, thumbprintsElsewhere: Set<String>) -> KeySite? {
        let ids = Set(winner.devices.map(\.id))
        let thumbprints = Set(winner.devices.map(\.certificate.thumbprint))
        let missing = loser.devices.filter {
            !ids.contains($0.id) && !thumbprints.contains($0.certificate.thumbprint)
                && !thumbprintsElsewhere.contains($0.certificate.thumbprint)
        }
        let loserIDs = Set(loser.devices.map(\.id))
        let loserThumbprints = Set(loser.devices.map(\.certificate.thumbprint))
        let movedAway = Set(winner.devices.filter {
            !loserIDs.contains($0.id) && !loserThumbprints.contains($0.certificate.thumbprint)
                && thumbprintsElsewhere.contains($0.certificate.thumbprint)
        }.map(\.id))
        guard !missing.isEmpty || !movedAway.isEmpty else { return nil }
        var merged = winner
        merged.devices.removeAll { movedAway.contains($0.id) }
        merged.devices += missing
        return merged
    }
}

extension KeyFolder: KeyLibraryStoredRecord {
    static var recordType: KeyLibraryRecordType { .folder }
    var contentFiles: [KeyLibraryContentFile] { [] }
}

extension ReceivedDKDM: KeyLibraryStoredRecord {
    static var recordType: KeyLibraryRecordType { .dkdm }
    var contentFiles: [KeyLibraryContentFile] {
        [KeyLibraryContentFile(directory: KeyLibraryRecordType.dkdm.directoryName, name: file)]
    }
}

extension IssuedKeyRecord: KeyLibraryStoredRecord {
    static var recordType: KeyLibraryRecordType { .history }
    var contentFiles: [KeyLibraryContentFile] { [] }
}

public enum KeyLibraryFiles {

    public static let formatVersion = 2
    static let formatFileName = "KeyLibrary.format"
    /// The single-file library of 1.3.1 and earlier.
    static let v1FileName = "KeyLibrary.json"
    static let migratedV1FileName = "KeyLibrary-v1-migrated.json"
    static let tombstonesDirectoryName = "Tombstones"
    static let certificatesDirectoryName = "Certificates"
    static let unreadableDirectoryName = "Unreadable"
    static let conflictsDirectoryName = "Conflicts"

    /// How long a deletion is remembered. A station that has been off the
    /// shared folder for longer than this may bring a deleted record back —
    /// the price of not keeping every deletion forever.
    public static let tombstoneLifetime: TimeInterval = 180 * 86_400

    /// How old a certificate or DKDM file must be before nothing referring to
    /// it is reason enough to remove it. With a shared library, the record
    /// that refers to a file can arrive after the file does — or a device can
    /// be moved between two sites whose records arrive one at a time — and a
    /// file removed in that gap is a projector the address book can no longer
    /// issue for.
    public static let unusedFileGracePeriod: TimeInterval = 30 * 86_400

    static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    // MARK: Serialising access to one folder

    // The store writes on the main actor; a sync writes into the same local
    // folder from a background task. Each holds this while it reads and
    // writes the local records, so neither ever decides on a version of a
    // record the other is halfway through replacing. Only fast, local-disk
    // work happens under it — a slow network share is read and written
    // outside — so the main actor waits milliseconds at most.
    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var locks: [String: NSLock] = [:]

    public static func withLock<T>(_ root: URL, _ body: () throws -> T) rethrows -> T {
        let key = root.standardizedFileURL.path
        registryLock.lock()
        let lock: NSLock
        if let existing = locks[key] {
            lock = existing
        } else {
            lock = NSLock()
            locks[key] = lock
        }
        registryLock.unlock()
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    // MARK: What changed on disk, and since when

    // The store keeps the library in memory and writes only what it changed.
    // Anything else that writes the same folder — a sync pass, a restore —
    // leaves the store's copy behind until it catches up, and an edit made
    // on that stale copy would write an old version of a record over the new
    // one just pulled. So every writer notes here, under `withLock`, which
    // records it wrote; the store remembers the generation it last read and,
    // seeing it moved, reads those records again before it changes anything,
    // and reads only those when it catches up after a pass, rather than the
    // whole library.

    private struct Journal {
        var generation = 0
        var entries: [(generation: Int, refs: Set<KeyLibraryRecordRef>?)] = []
        /// The newest generation no longer in `entries`.
        var forgottenThrough = 0
    }

    private static let journalLock = NSLock()
    nonisolated(unsafe) private static var journals: [String: Journal] = [:]
    /// Enough for a long day of passes; a store further behind reads all.
    private static let journalLength = 512

    /// Notes that `refs` changed in `root` — nil when it is not known which,
    /// and everything must be read again. Returns the new generation.
    @discardableResult
    static func noteChanges(in root: URL, _ refs: Set<KeyLibraryRecordRef>?) -> Int {
        let key = root.standardizedFileURL.path
        return journalLock.withLock {
            var journal = journals[key] ?? Journal()
            journal.generation += 1
            journal.entries.append((journal.generation, refs))
            if journal.entries.count > journalLength {
                let dropped = journal.entries.removeFirst()
                journal.forgottenThrough = dropped.generation
            }
            journals[key] = journal
            return journal.generation
        }
    }

    /// How many times the folder's records were written through this files
    /// layer since the app started.
    public static func generation(of root: URL) -> Int {
        journalLock.withLock { journals[root.standardizedFileURL.path]?.generation ?? 0 }
    }

    /// The records changed after `generation`; nil when that is not known.
    static func changes(in root: URL, since generation: Int) -> Set<KeyLibraryRecordRef>? {
        journalLock.withLock {
            guard let journal = journals[root.standardizedFileURL.path] else { return [] }
            guard generation >= journal.forgottenThrough else { return nil }
            var out = Set<KeyLibraryRecordRef>()
            for entry in journal.entries where entry.generation > generation {
                guard let refs = entry.refs else { return nil }
                out.formUnion(refs)
            }
            return out
        }
    }

    // MARK: Paths

    static func directory(_ type: KeyLibraryRecordType, in root: URL) -> URL {
        root.appendingPathComponent(type.directoryName, isDirectory: true)
    }

    static func canonicalName(_ id: UUID) -> String { "\(id.uuidString).json" }

    static func recordURL(_ id: UUID, _ type: KeyLibraryRecordType, in root: URL) -> URL {
        directory(type, in: root).appendingPathComponent(canonicalName(id))
    }

    static func tombstoneURL(_ id: UUID, in root: URL) -> URL {
        root.appendingPathComponent(tombstonesDirectoryName, isDirectory: true)
            .appendingPathComponent(canonicalName(id))
    }

    /// A file name a record may give for its certificate or DKDM file: one
    /// plain name inside its own folder, with the extension that folder
    /// holds. The store only ever writes "<hex>.pem" and "<hex>.xml", but
    /// records now arrive from a shared folder and from backups kept in a
    /// cloud folder, and a name is joined to a path before a file is read,
    /// copied or REMOVED. "../../DCPSigner/leaf.key" in a site pulled from
    /// the share would have a routine removal delete this facility's
    /// private key.
    static func isSafeContentFileName(_ name: String, in directory: String) -> Bool {
        let ext: String
        switch directory {
        case certificatesDirectoryName: ext = ".pem"
        case KeyLibraryRecordType.dkdm.directoryName: ext = ".xml"
        default: return false
        }
        return !name.isEmpty && name.utf8.count <= 255
            && !name.hasPrefix(".")
            && !name.contains("/") && !name.contains("\\") && !name.contains("\0")
            && name.lowercased().hasSuffix(ext) && name.count > ext.count
    }

    /// A record naming a file outside its folder.
    struct UnsafeFileName: Error {
        var name: String
    }

    /// A record's file, or a sync client's copy of one: every visible JSON
    /// file. Dot files are left alone — "._x.json" is the AppleDouble shadow
    /// an SMB share or a FAT disk keeps beside a file, never a record.
    static func isRecordFileName(_ name: String) -> Bool {
        !name.hasPrefix(".") && name.lowercased().hasSuffix(".json")
    }

    // MARK: Scanning a record folder

    struct Stamp: Equatable, Sendable {
        var id: UUID
        var at: Date
        var by: String
    }

    struct Scanned<T> {
        var value: T
        var data: Data
        var stamp: Stamp
        var fileName: String
    }

    struct ScanResult<T> {
        var items: [UUID: Scanned<T>] = [:]
        /// Copies of a record merged into its one canonical file.
        var copiesResolved = 0
        /// Files set aside in Unreadable/.
        var quarantined = 0
        /// Files that did not decode and were left where they are.
        var leftInPlace = 0
        /// The ids of files that did not decode, when their name says.
        var unreadableIDs: Set<UUID> = []
        /// Losing copies kept in Conflicts/.
        var conflictsKept = 0
    }

    /// Whether version `a` of a record beats version `b`: the later change,
    /// then — two stations stamping the same second — the greater station
    /// name, then `tiebreak`, so every station picks the same one.
    static func wins(_ a: Stamp, over b: Stamp, tiebreak: () -> Bool) -> Bool {
        if a.at != b.at { return a.at > b.at }
        if a.by != b.by { return a.by > b.by }
        return tiebreak()
    }

    /// Reads every JSON file in `dir` — not only `<uuid>.json`, because a
    /// sync client that saw two versions of a file keeps both, under its own
    /// naming: Dropbox's "X (Station's conflicted copy 2026-…).json",
    /// Nextcloud's "X (conflicted copy 2026-…).json", Google Drive's
    /// "X (1).json", Syncthing's "X.sync-conflict-….json". Files are grouped
    /// by the id inside them, whatever they are called; the newest version
    /// is written to the canonical name and the others are removed, so the
    /// conflict resolves itself instead of piling up.
    ///
    /// A file that does not decode is moved to Unreadable/ — kept for a
    /// person to look at, and out of the way of every later load — but only
    /// in a station's own library (`quarantine`). In the shared folder it is
    /// left where it is: the likeliest reason is a later version of AlphaDCP
    /// at another station, and moving it would take that station's record
    /// out of the folder for every station, only for it to be pushed again
    /// and set aside again on every pass. An empty or unreadable-from-disk
    /// file is skipped either way: that is what a file still being written
    /// by a sync client looks like.
    ///
    /// A losing copy that `keepAside` says holds changes the winner lacks is
    /// kept in the Conflicts/ folder of `conflictsRoot` — the station's own
    /// library, by default `root` — rather than removed.
    static func scan<T>(_ dir: URL, root: URL, quarantine shouldQuarantine: Bool = true,
                        conflictsRoot: URL? = nil,
                        decode: (Data) throws -> T, stamp: (T) -> Stamp,
                        keepAside: ((_ loser: T, _ winner: T) -> Bool)? = nil) -> ScanResult<T> {
        let fm = FileManager.default
        var result = ScanResult<T>()
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return result }
        var groups: [UUID: [Scanned<T>]] = [:]
        var undecodable = Set<String>()
        let cached = DecodeCache.entries(for: dir)
        var seen: [String: DecodeCache.Entry] = [:]
        for name in names.sorted() where isRecordFileName(name) {
            let url = dir.appendingPathComponent(name)
            let attributes = DecodeCache.attributes(of: url)
            let value: T, data: Data
            if let attributes, let entry = cached[name], entry.matches(attributes), let known = entry.value as? T {
                // Unchanged since the last scan: the decoded record is reused.
                // A library of years of history is thousands of files, and
                // decoding them all on every pass holds the lock the editor
                // waits on.
                value = known
                data = entry.data
                seen[name] = entry
            } else {
                guard let read = try? Data(contentsOf: url), !read.isEmpty else { continue }
                guard let decoded = try? decode(read) else {
                    undecodable.insert(name)
                    if let id = UUID(uuidString: String(name.dropLast(5))) { result.unreadableIDs.insert(id) }
                    if shouldQuarantine {
                        quarantine(url, root: root)
                        result.quarantined += 1
                    } else {
                        result.leftInPlace += 1
                    }
                    continue
                }
                value = decoded
                data = read
                if let attributes {
                    seen[name] = DecodeCache.Entry(attributes: attributes, data: read, value: decoded)
                }
            }
            let s = stamp(value)
            groups[s.id, default: []].append(Scanned(value: value, data: data, stamp: s, fileName: name))
        }
        DecodeCache.store(seen, for: dir)
        // A file is never removed under another record's canonical name, even
        // if it held the wrong record: that name is about to be written.
        let canonicalNames = Set(groups.keys.map(canonicalName))
        for (id, copies) in groups {
            guard var winner = copies.first else { continue }
            for copy in copies.dropFirst()
            where wins(copy.stamp, over: winner.stamp, tiebreak: { copy.fileName > winner.fileName }) {
                winner = copy
            }
            let canonical = canonicalName(id)
            if winner.fileName != canonical, undecodable.contains(canonical) {
                // The canonical file is one this version cannot read, left in
                // place: never written over. Every copy stays as it is.
                result.items[id] = winner
                continue
            }
            if let keepAside {
                for copy in copies where copy.fileName != winner.fileName && keepAside(copy.value, winner.value) {
                    if keepConflict(copy.data, stamp: copy.stamp, directory: dir.lastPathComponent,
                                    root: conflictsRoot ?? root) {
                        result.conflictsKept += 1
                    }
                }
            }
            if winner.fileName != canonical {
                do {
                    try winner.data.write(to: dir.appendingPathComponent(canonical), options: .atomic)
                } catch {
                    // The canonical file could not be written: leave every
                    // copy where it is and try again next time.
                    result.items[id] = winner
                    continue
                }
            }
            for copy in copies where copy.fileName != canonical && !canonicalNames.contains(copy.fileName) {
                try? fm.removeItem(at: dir.appendingPathComponent(copy.fileName))
            }
            result.copiesResolved += copies.count - 1
            winner.fileName = canonical
            result.items[id] = winner
        }
        return result
    }

    static func scanRecords<R: KeyLibraryStoredRecord>(_ type: R.Type, root: URL, quarantine: Bool = true,
                                                       conflictsRoot: URL? = nil) -> ScanResult<R> {
        let decoder = makeDecoder()
        return scan(directory(R.recordType, in: root), root: root, quarantine: quarantine,
                    conflictsRoot: conflictsRoot,
                    decode: { try decodeRecord(R.self, from: $0, decoder: decoder) },
                    stamp: { Stamp(id: $0.id, at: $0.updatedAt, by: $0.updatedBy) },
                    keepAside: { loser, winner in loser.holdsChangesMissing(from: winner) })
    }

    /// A record as read from any file: decoded, and refused — as a file that
    /// does not decode is — when it names a file outside its folder.
    static func decodeRecord<R: KeyLibraryStoredRecord>(_ type: R.Type, from data: Data,
                                                        decoder: JSONDecoder) throws -> R {
        let record = try decoder.decode(R.self, from: data)
        try record.checkContentFileNames()
        return record
    }

    static func scanTombstones(root: URL, quarantine: Bool = true) -> ScanResult<KeyLibraryTombstone> {
        let decoder = makeDecoder()
        return scan(root.appendingPathComponent(tombstonesDirectoryName, isDirectory: true), root: root,
                    quarantine: quarantine,
                    decode: { try decoder.decode(KeyLibraryTombstone.self, from: $0) },
                    stamp: { Stamp(id: $0.id, at: $0.deletedAt, by: $0.deletedBy) })
    }

    /// Keeps a version that lost to one made at the same time elsewhere, as
    /// Conflicts/<folder>-<id>-<station>-<time>.json in a station's own
    /// library — like Unreadable/, never synced, so the station whose pass
    /// settled the conflict can show it. Never deleted by the app, never
    /// read back: it is there so nothing two stations did at once disappears
    /// without a trace. The same version is kept once. Returns whether a
    /// file was written.
    @discardableResult
    static func keepConflict(_ data: Data, stamp: Stamp, directory: String, root: URL) -> Bool {
        let fm = FileManager.default
        let dir = root.appendingPathComponent(conflictsDirectoryName, isDirectory: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let station = stamp.by.isEmpty ? "unknown" : KeyLibraryBackup.safeStation(stamp.by)
        let name = "\(directory)-\(stamp.id.uuidString)-\(station)-\(formatter.string(from: stamp.at)).json"
        let url = dir.appendingPathComponent(name)
        guard !fm.fileExists(atPath: url.path) else { return false }
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// The versions kept in Conflicts/.
    public static func keptConflicts(in root: URL) -> [URL] {
        let dir = root.appendingPathComponent(conflictsDirectoryName, isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter(isRecordFileName).sorted().map { dir.appendingPathComponent($0) }
    }

    /// Moves a file into Unreadable/, prefixed with the folder it came from
    /// and never over another file already there.
    static func quarantine(_ url: URL, root: URL) {
        let fm = FileManager.default
        let aside = root.appendingPathComponent(unreadableDirectoryName, isDirectory: true)
        try? fm.createDirectory(at: aside, withIntermediateDirectories: true)
        let base = "\(url.deletingLastPathComponent().lastPathComponent)-\(url.lastPathComponent)"
        var target = aside.appendingPathComponent(base)
        if fm.fileExists(atPath: target.path) {
            target = aside.appendingPathComponent("\(UUID().uuidString.prefix(8))-\(base)")
        }
        try? fm.moveItem(at: url, to: target)
    }

    // MARK: Loading

    /// The library as it is on disk. Conflict copies are resolved, deletions
    /// applied — a record no newer than its tombstone is removed, a tombstone
    /// older than its record is — and tombstones past their lifetime pruned.
    static func load(root: URL, now: Date) -> KeyLibrary {
        var sites = scanRecords(KeySite.self, root: root).items
        var folders = scanRecords(KeyFolder.self, root: root).items
        var dkdms = scanRecords(ReceivedDKDM.self, root: root).items
        var history = scanRecords(IssuedKeyRecord.self, root: root).items
        let tombstones = scanTombstones(root: root).items

        func bury<R: KeyLibraryStoredRecord>(_ items: inout [UUID: Scanned<R>]) {
            for (id, tomb) in tombstones {
                guard let record = items[id] else { continue }
                if record.stamp.at <= tomb.stamp.at {
                    try? FileManager.default.removeItem(at: recordURL(id, R.recordType, in: root))
                    items[id] = nil
                } else {
                    try? FileManager.default.removeItem(at: tombstoneURL(id, in: root))
                }
            }
        }
        bury(&sites)
        bury(&folders)
        bury(&dkdms)
        bury(&history)
        pruneTombstones(tombstones, root: root, now: now)

        var library = KeyLibrary(
            sites: sites.values.map(\.value),
            folders: folders.values.map(\.value),
            receivedDKDMs: dkdms.values.map(\.value),
            history: history.values.map(\.value))
        sortInLoadOrder(&library)
        library.formatVersion = formatVersion
        return library
    }

    static func sortInLoadOrder(_ library: inout KeyLibrary) {
        library.sites.sort(by: nameThenID)
        library.folders.sort(by: nameThenID)
        library.receivedDKDMs.sort { ($0.received, $0.id.uuidString) < ($1.received, $1.id.uuidString) }
        library.history.sort { ($0.issued, $0.id.uuidString) < ($1.issued, $1.id.uuidString) }
    }

    /// `library` with the records named in `refs` read again from disk —
    /// what a full load would give for them, without reading the rest. A
    /// record whose file is gone, or that its tombstone buries, leaves.
    static func reading(_ refs: Set<KeyLibraryRecordRef>, into library: KeyLibrary, root: URL) -> KeyLibrary {
        guard !refs.isEmpty else { return library }
        var out = library
        let decoder = makeDecoder()
        func tombstoneTime(_ id: UUID) -> Date? {
            guard let data = try? Data(contentsOf: tombstoneURL(id, in: root)) else { return nil }
            return (try? decoder.decode(KeyLibraryTombstone.self, from: data))?.deletedAt
        }
        func refresh<R: KeyLibraryStoredRecord>(_ records: inout [R], _ id: UUID) {
            let fresh = (try? Data(contentsOf: recordURL(id, R.recordType, in: root)))
                .flatMap { try? decodeRecord(R.self, from: $0, decoder: decoder) }
            records.removeAll { $0.id == id }
            guard let fresh, fresh.id == id else { return }
            if let buried = tombstoneTime(id), fresh.updatedAt <= buried { return }
            records.append(fresh)
        }
        for ref in refs {
            switch ref.type {
            case .site: refresh(&out.sites, ref.id)
            case .folder: refresh(&out.folders, ref.id)
            case .dkdm: refresh(&out.receivedDKDMs, ref.id)
            case .history: refresh(&out.history, ref.id)
            }
        }
        sortInLoadOrder(&out)
        return out
    }

    // Files come back in no particular order; this one is stable, so two
    // loads of the same folder give equal libraries.
    private static func nameThenID(_ a: KeySite, _ b: KeySite) -> Bool {
        (a.name, a.id.uuidString) < (b.name, b.id.uuidString)
    }

    private static func nameThenID(_ a: KeyFolder, _ b: KeyFolder) -> Bool {
        (a.name, a.id.uuidString) < (b.name, b.id.uuidString)
    }

    static func pruneTombstones(_ tombstones: [UUID: Scanned<KeyLibraryTombstone>], root: URL, now: Date) {
        let cutoff = now.addingTimeInterval(-tombstoneLifetime)
        for (id, tomb) in tombstones where tomb.stamp.at < cutoff {
            try? FileManager.default.removeItem(at: tombstoneURL(id, in: root))
        }
    }

    // MARK: Writing

    /// Creates the record folders and the format marker, if missing.
    static func ensureLayout(_ root: URL) throws {
        let fm = FileManager.default
        for type in KeyLibraryRecordType.allCases {
            try fm.createDirectory(at: directory(type, in: root), withIntermediateDirectories: true)
        }
        try fm.createDirectory(at: root.appendingPathComponent(tombstonesDirectoryName, isDirectory: true),
                               withIntermediateDirectories: true)
        let format = root.appendingPathComponent(formatFileName)
        if !fm.fileExists(atPath: format.path) {
            try Data("{\"formatVersion\": \(formatVersion)}\n".utf8).write(to: format, options: .atomic)
        }
    }

    /// The format a folder declares; nil when it has no marker.
    static func declaredFormatVersion(_ root: URL) -> Int? {
        guard let data = try? Data(contentsOf: root.appendingPathComponent(formatFileName)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["formatVersion"] as? Int
    }

    static func write<R: KeyLibraryStoredRecord>(_ record: R, root: URL, encoder: JSONEncoder) throws {
        try encoder.encode(record).write(to: recordURL(record.id, R.recordType, in: root), options: .atomic)
    }

    /// Writes what changed between two versions of the library: every record
    /// that is new or different, and a tombstone for every record that went.
    /// Nothing else is touched — a record another station changed, pulled in
    /// since this station last loaded, stays as it was pulled unless this
    /// change is to that same record.
    ///
    /// The order is chosen for a write that fails halfway — a full disk, a
    /// folder made read-only: records that gain something or are new come
    /// first, then the sites that lose screens, then the deletions. Moving
    /// screens to a new site, cut short, then leaves them in both sites — a
    /// duplicate anyone can see and remove — never in neither, which is a
    /// projector gone from every station once the sync carries the source
    /// site across. `written` says what reached the disk even when it throws.
    static func writeChanges(from old: KeyLibrary, to new: KeyLibrary, root: URL,
                             at date: Date, by station: String,
                             written: inout Set<KeyLibraryRecordRef>) throws {
        try ensureLayout(root)
        let encoder = makeEncoder()
        var writes: [(rank: Int, ref: KeyLibraryRecordRef, write: () throws -> Void)] = []
        var deletions: [(ref: KeyLibraryRecordRef, delete: () throws -> Void)] = []
        collect(old.sites, new.sites, root: root, encoder: encoder, at: date, by: station,
                writes: &writes, deletions: &deletions)
        collect(old.folders, new.folders, root: root, encoder: encoder, at: date, by: station,
                writes: &writes, deletions: &deletions)
        collect(old.receivedDKDMs, new.receivedDKDMs, root: root, encoder: encoder, at: date, by: station,
                writes: &writes, deletions: &deletions)
        collect(old.history, new.history, root: root, encoder: encoder, at: date, by: station,
                writes: &writes, deletions: &deletions)
        for item in writes.enumerated().sorted(by: { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }) {
            try item.element.write()
            written.insert(item.element.ref)
        }
        for item in deletions {
            // Noted before the attempt: a tombstone written but a record not
            // removed is still a change the store must read back.
            written.insert(item.ref)
            try item.delete()
        }
    }

    @discardableResult
    static func writeChanges(from old: KeyLibrary, to new: KeyLibrary, root: URL,
                             at date: Date, by station: String) throws -> Set<KeyLibraryRecordRef> {
        var written = Set<KeyLibraryRecordRef>()
        try writeChanges(from: old, to: new, root: root, at: date, by: station, written: &written)
        return written
    }

    private static func collect<R: KeyLibraryStoredRecord>(
        _ old: [R], _ new: [R], root: URL, encoder: JSONEncoder, at date: Date, by station: String,
        writes: inout [(rank: Int, ref: KeyLibraryRecordRef, write: () throws -> Void)],
        deletions: inout [(ref: KeyLibraryRecordRef, delete: () throws -> Void)]
    ) {
        let fm = FileManager.default
        let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let remaining = Set(new.map(\.id))
        for record in new where before[record.id] != record {
            let ref = KeyLibraryRecordRef(R.recordType, record.id)
            let rank = losesContentFiles(before[record.id], record) ? 1 : 0
            writes.append((rank, ref, {
                try write(record, root: root, encoder: encoder)
                // Written after a deletion, it is newer than its tombstone;
                // the tombstone would be dropped on the next load anyway.
                let tomb = tombstoneURL(record.id, in: root)
                if fm.fileExists(atPath: tomb.path) { try? fm.removeItem(at: tomb) }
            }))
        }
        for record in old where !remaining.contains(record.id) {
            // The tombstone first: interrupted between the two, the record is
            // still buried by it on the next load. It is never older than the
            // version it buries — that version may carry another station's
            // clock, running ahead of this one, and a deletion stamped before
            // it would lose to it and bring the record straight back. It
            // records what it was made after seeing (`KeyLibraryTombstone.seen`).
            let tomb = KeyLibraryTombstone(id: record.id, type: R.recordType,
                                           deletedAt: max(date, record.updatedAt), deletedBy: station,
                                           seen: record.seenIncludingItself)
            deletions.append((KeyLibraryRecordRef(R.recordType, record.id), {
                try encoder.encode(tomb).write(to: tombstoneURL(record.id, in: root), options: .atomic)
                try? fm.removeItem(at: recordURL(record.id, R.recordType, in: root))
            }))
        }
    }

    /// Whether the new version of a record names fewer files than the old —
    /// a site that lost screens.
    private static func losesContentFiles<R: KeyLibraryStoredRecord>(_ old: R?, _ new: R) -> Bool {
        guard let old else { return false }
        return !Set(old.contentFiles).isSubset(of: Set(new.contentFiles))
    }

    // MARK: Migrating a 1.3.1 library

    public enum MigrationOutcome: Equatable, Sendable {
        case notNeeded
        case migrated(records: Int)
        /// KeyLibrary.json did not decode and was renamed to this.
        case setAside(URL)
    }

    /// Turns a single-file library into records.
    ///
    /// Whenever KeyLibrary.json is present, its records are merged into the
    /// record folders — a record already there is replaced only by a newer
    /// version — then the format marker is written and the file renamed to
    /// KeyLibrary-v1-migrated.json, which is kept. The rename comes last, so a
    /// migration interrupted anywhere simply runs again on the next launch,
    /// and running it again changes nothing that was already written. The
    /// same holds if an older build was run in between and wrote a new
    /// KeyLibrary.json: what it added is merged in, not lost.
    ///
    /// Records from 1.3.1 carry no stamps. They are given the file's
    /// modification date — the last time anything in them could have changed
    /// — and this station's name, so that a station joining a shared library
    /// later competes with what is there on honest terms.
    @discardableResult
    public static func migrateIfNeeded(root: URL, station: String, now: Date = Date()) throws -> MigrationOutcome {
        let fm = FileManager.default
        let v1 = root.appendingPathComponent(v1FileName)
        guard fm.fileExists(atPath: v1.path), let data = try? Data(contentsOf: v1) else { return .notNeeded }
        guard var library = try? makeDecoder().decode(KeyLibrary.self, from: data) else {
            // Never overwrite what could not be read: set it aside, so that
            // starting from an empty library does not silently replace forty
            // cinemas with none.
            let aside = root.appendingPathComponent(
                "KeyLibrary-unreadable-\(Int(now.timeIntervalSince1970)).json")
            try? fm.moveItem(at: v1, to: aside)
            return .setAside(aside)
        }
        let modified = (try? fm.attributesOfItem(atPath: v1.path)[.modificationDate] as? Date) ?? now
        let stampDate = Date(timeIntervalSince1970: modified.timeIntervalSince1970.rounded(.down))
        stampUnstamped(&library.sites, at: stampDate, by: station)
        stampUnstamped(&library.folders, at: stampDate, by: station)
        stampUnstamped(&library.receivedDKDMs, at: stampDate, by: station)
        stampUnstamped(&library.history, at: stampDate, by: station)
        // A 1.3.1 library was this station's alone: every DKDM in it was
        // received, and its keys stored, here.
        for i in library.receivedDKDMs.indices where library.receivedDKDMs[i].receivedBy.isEmpty {
            library.receivedDKDMs[i].receivedBy = station
        }

        try ensureLayout(root)
        let encoder = makeEncoder()
        var count = 0
        count += try mergeIn(library.sites, root: root, encoder: encoder)
        count += try mergeIn(library.folders, root: root, encoder: encoder)
        count += try mergeIn(library.receivedDKDMs, root: root, encoder: encoder)
        count += try mergeIn(library.history, root: root, encoder: encoder)

        var target = root.appendingPathComponent(migratedV1FileName)
        if fm.fileExists(atPath: target.path) {
            target = root.appendingPathComponent("KeyLibrary-v1-migrated-\(Int(now.timeIntervalSince1970)).json")
        }
        try fm.moveItem(at: v1, to: target)
        return .migrated(records: count)
    }

    private static func stampUnstamped<R: KeyLibraryRecord>(_ records: inout [R], at date: Date, by station: String) {
        for i in records.indices {
            if records[i].updatedAt == .distantPast { records[i].updatedAt = date }
            if records[i].updatedBy.isEmpty { records[i].updatedBy = station }
        }
    }

    /// Writes each record unless the folder already holds the same or a
    /// newer version of it. Returns how many were written.
    private static func mergeIn<R: KeyLibraryStoredRecord>(_ records: [R], root: URL,
                                                           encoder: JSONEncoder) throws -> Int {
        let decoder = makeDecoder()
        var written = 0
        for record in records {
            let url = recordURL(record.id, R.recordType, in: root)
            let data = try encoder.encode(record)
            if let existingData = try? Data(contentsOf: url),
               let existing = try? decoder.decode(R.self, from: existingData) {
                let mine = Stamp(id: record.id, at: record.updatedAt, by: record.updatedBy)
                let theirs = Stamp(id: existing.id, at: existing.updatedAt, by: existing.updatedBy)
                guard existingData != data,
                      wins(mine, over: theirs, tiebreak: { existingData.lexicographicallyPrecedes(data) })
                else { continue }
            }
            try data.write(to: url, options: .atomic)
            written += 1
        }
        return written
    }

    // MARK: Files nothing refers to

    /// Removes the certificate and DKDM files no record refers to any more —
    /// but only those older than the grace period, for the reason given
    /// there. Returns the names removed.
    @discardableResult
    static func removeUnusedFiles(root: URL, library: KeyLibrary, now: Date) -> [String] {
        var used: [String: Set<String>] = [:]
        for site in library.sites {
            for file in site.contentFiles { used[file.directory, default: []].insert(file.name) }
        }
        for dkdm in library.receivedDKDMs {
            for file in dkdm.contentFiles { used[file.directory, default: []].insert(file.name) }
        }
        var removed: [String] = []
        for (dirName, ext) in [(certificatesDirectoryName, "pem"), (KeyLibraryRecordType.dkdm.directoryName, "xml")] {
            let dir = root.appendingPathComponent(dirName, isDirectory: true)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            for name in names where name.lowercased().hasSuffix(".\(ext)") && !(used[dirName]?.contains(name) ?? false) {
                if removeIfOld(name, in: dirName, root: root, now: now) { removed.append(name) }
            }
        }
        return removed
    }

    /// Removes `<root>/<directory>/<name>` if it was last written before the
    /// grace period — and never anything else: a name that is not a plain
    /// certificate or DKDM file name in that folder is refused, whatever a
    /// record said (see `isSafeContentFileName`).
    @discardableResult
    static func removeIfOld(_ name: String, in directory: String, root: URL, now: Date) -> Bool {
        guard isSafeContentFileName(name, in: directory) else { return false }
        let folder = root.appendingPathComponent(directory, isDirectory: true).standardizedFileURL
        let url = folder.appendingPathComponent(name).standardizedFileURL
        guard url.deletingLastPathComponent().path == folder.path else { return false }
        let fm = FileManager.default
        guard let modified = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
              modified < now.addingTimeInterval(-unusedFileGracePeriod) else { return false }
        return (try? fm.removeItem(at: url)) != nil
    }
}

// MARK: - Decoded records, kept between scans

/// What the last scan of each record folder decoded, keyed by file name and
/// checked against the file's inode, size and modification date. A file
/// replaced by an atomic write has a new inode; one rewritten in place by a
/// sync client has a new date and usually a new size. Anything that does not
/// match is read and decoded again.
enum DecodeCache {
    struct Attributes: Equatable {
        var fileNumber: UInt64
        var size: UInt64
        var modified: Date
    }

    struct Entry {
        var attributes: Attributes
        var data: Data
        var value: Any

        func matches(_ other: Attributes) -> Bool { attributes == other }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var folders: [String: [String: Entry]] = [:]

    static func attributes(of url: URL) -> Attributes? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = (a[.systemFileNumber] as? NSNumber)?.uint64Value,
              let size = (a[.size] as? NSNumber)?.uint64Value,
              let modified = a[.modificationDate] as? Date else { return nil }
        return Attributes(fileNumber: number, size: size, modified: modified)
    }

    static func entries(for dir: URL) -> [String: Entry] {
        lock.withLock { folders[dir.standardizedFileURL.path] ?? [:] }
    }

    /// Replaces what is kept for `dir` — so files gone since are forgotten.
    static func store(_ entries: [String: Entry], for dir: URL) {
        lock.withLock { folders[dir.standardizedFileURL.path] = entries }
    }
}

