import Foundation

// MARK: - A shared library: two replicas, reconciled
//
// Every station keeps working on its own copy of the library, in Application
// Support, exactly as when nothing is shared. A shared folder — a NAS share on
// the facility's network, or a folder a Nextcloud, Dropbox or Google Drive
// client keeps in step — holds one more copy, in the same layout, and a pass
// of `reconcile` brings the two into agreement.
//
// Why replicas rather than opening the library straight off the share: a
// booking clerk with the share unmounted, or a laptop on a train, still needs
// the address book, and a library that only exists on the NAS is a library
// nobody can use when the NAS is down. A replica also keeps the slow part —
// the network — out of every edit: the store writes to local disk and the
// sync carries it across when it can.
//
// The rule for every record is the one the files layer already uses for a
// sync client's conflict copies: the newest version wins, wherever it is, and
// a deletion is a tombstone that beats every version older than itself.
// Nothing is ever replaced wholesale; a pass only ever copies a newer version
// of one record over an older one, or applies a deletion.
//
// The pass itself is pure file work with no timers and no UI, so it can be
// tested with two temporary folders. When and how often it runs is the app's
// business (KeyLibrarySyncController).

public enum KeyLibrarySync {

    public struct SyncReport: Equatable, Sendable {
        /// Record changes written into the local library: newer versions and
        /// deletions from the shared folder.
        public var pulled = 0
        /// Record changes written into the shared folder.
        public var pushed = 0
        /// Records a sync client had kept in several copies side by side —
        /// its "conflicted copy" files — merged back into one by their
        /// stamps. A record that merely differs between the two folders is
        /// not counted: without the version both started from, an edit on
        /// one side and an edit on each look the same, and the newer wins
        /// either way.
        public var conflictsResolved = 0
        /// Certificate and DKDM files copied in each direction.
        public var filesPulled = 0
        public var filesPushed = 0
        /// Files that did not decode: set aside in Unreadable/ here, left
        /// where they are in the shared folder.
        public var unreadable = 0
        /// Versions that lost to one made at the same time at another
        /// station, kept in Conflicts/ (see `KeyLibraryFiles.keepConflict`).
        public var conflictsKept = 0
        /// Whether anything the local store shows may have changed — the
        /// store needs a reload.
        public var localChanged = false

        public init() {}
    }

    public enum SyncError: Error, Equatable, LocalizedError {
        /// The folder is not there: an unmounted share, a disconnected disk,
        /// a cloud folder on a machine that is offline.
        case unreachable(path: String)
        /// One folder is inside the other; a pass would copy the library
        /// into itself.
        case nested
        /// The folder holds files that are not a key library. Writing a
        /// library into someone's Documents folder is not what was meant.
        case notALibrary(path: String)
        /// Written by a later version, with a layout this one does not know.
        case newerFormat(Int)

        public var errorDescription: String? {
            switch self {
            case .unreachable(let path):
                let pathText = path
                return String(localized: "The shared folder can't be reached: \(pathText)")
            case .nested:
                return String(localized: "The shared folder and this station's library can't be inside one another.")
            case .notALibrary(let path):
                let pathText = path
                return String(localized: "\(pathText) holds other files and no key library. Choose an empty folder, or one that already holds a shared library.")
            case .newerFormat:
                return String(localized: "This shared library was written by a newer version of AlphaDCP. Update this station before syncing with it.")
            }
        }
    }

    // MARK: Reconciling

    /// One pass: after it, both folders hold the same records, the same
    /// tombstones, and every certificate and DKDM file a record names.
    ///
    /// On first join the shared folder may be empty — it is given the
    /// format marker and receives everything — or already hold a library,
    /// in which case the two are merged, record by record. Neither side is
    /// ever replaced by the other.
    ///
    /// The shared side is read and written without the local lock, since it
    /// may be slow; the local side is read, and later written, under it.
    /// Each write re-reads the file it replaces and backs off if that file
    /// changed since the pass read it and is now the newer version — an edit
    /// made at this station during the pass, or by another station in the
    /// shared folder, is never overwritten by an older one.
    ///
    /// Every local record the pass writes is noted in the files layer's
    /// journal, under the lock, before anything slow happens: the store sees
    /// at once that its copy is behind, and an edit made on it before it has
    /// caught up is made on the pulled version, not over it.
    @discardableResult
    public static func reconcile(local: URL, shared: URL, station: String,
                                 now: Date = Date()) throws -> SyncReport {
        try checkSeparate(local, shared)
        try checkUsable(shared)

        var report = SyncReport()
        _ = try? KeyLibraryFiles.migrateIfNeeded(root: shared, station: station, now: now)
        let theirs = Side.read(shared, quarantine: false, conflictsInto: local)
        let ours = KeyLibraryFiles.withLock(local) { () -> Side in
            let migrated = (try? KeyLibraryFiles.migrateIfNeeded(root: local, station: station, now: now))
                .map { $0 != .notNeeded } ?? false
            let side = Side.read(local)
            if migrated || side.copiesResolved + side.unreadable > 0 {
                KeyLibraryFiles.noteChanges(in: local, nil)
            }
            return side
        }
        report.conflictsResolved += theirs.copiesResolved + ours.copiesResolved
        report.unreadable += theirs.unreadable + ours.unreadable
        report.conflictsKept += theirs.conflictsKept + ours.conflictsKept
        if ours.copiesResolved + ours.unreadable > 0 { report.localChanged = true }

        let plan = Plan.reconciling(ours, theirs, station: station)

        // Files before records, in both directions, so that no station ever
        // sees a record naming a certificate that has not arrived yet.
        report.filesPulled = copy(plan.filesToPull, from: shared, to: local)
        report.filesPushed = copy(plan.filesToPush, from: local, to: shared)

        // Versions about to be replaced are kept first, on this station.
        report.conflictsKept += keep(plan.keep, in: local)

        try KeyLibraryFiles.ensureLayout(local)
        report.pulled = KeyLibraryFiles.withLock(local) { () -> Int in
            var changed = Set<KeyLibraryRecordRef>()
            let count = apply(plan.local, to: local, changed: &changed)
            if !changed.isEmpty { KeyLibraryFiles.noteChanges(in: local, changed) }
            return count
        }
        if report.pulled > 0 || report.filesPulled > 0 { report.localChanged = true }
        try KeyLibraryFiles.ensureLayout(shared)
        report.pushed = apply(plan.shared, to: shared)

        KeyLibraryFiles.pruneTombstones(KeyLibraryFiles.scanTombstones(root: shared).items, root: shared, now: now)
        KeyLibraryFiles.withLock(local) {
            KeyLibraryFiles.pruneTombstones(KeyLibraryFiles.scanTombstones(root: local).items, root: local, now: now)
        }
        return report
    }

    /// One way only: every record of `source` that is newer than the local
    /// version, or that the local library does not have, goes in. Nothing in
    /// the local library is removed or replaced by an older version, and the
    /// source's tombstones are ignored — this is a restore, and its point is
    /// to bring things back.
    ///
    /// A record restored because it was deleted HERE — its tombstone is in
    /// the local library — is stamped now, by this station: that tombstone,
    /// and the same one at other stations, is older than the restore, which
    /// then reaches every replica instead of being buried again by the next
    /// sync.
    ///
    /// A record the local library simply lacks keeps the stamps it has in
    /// the backup. That is the new Mac restoring last week's backup before
    /// joining the shared folder, or a station that had not pulled a record
    /// yet: stamped now, last week's version of every cinema would beat
    /// every edit made since, at every station, and every deletion since
    /// would be undone. With its own stamps, a newer version anywhere still
    /// wins, and a deletion made since still buries it.
    @discardableResult
    public static func merge(from source: URL, into local: URL, station: String,
                             now: Date = Date()) throws -> SyncReport {
        try checkSeparate(local, source)
        var report = SyncReport()
        _ = try? KeyLibraryFiles.migrateIfNeeded(root: source, station: station, now: now)
        let theirs = Side.read(source)
        let ours = KeyLibraryFiles.withLock(local) { () -> Side in
            let side = Side.read(local)
            if side.copiesResolved + side.unreadable > 0 { KeyLibraryFiles.noteChanges(in: local, nil) }
            return side
        }
        report.unreadable = theirs.unreadable + ours.unreadable

        var plan = Plan()
        for (id, record) in theirs.records {
            if let mine = ours.records[id] {
                if mine.data != record.data, record.beats(mine) {
                    plan.local.append(.write(record))
                }
            } else if let tomb = ours.tombstones[id] {
                // Later than the deletion it undoes, even one stamped by a
                // clock running ahead of this one.
                let at = max(wholeSecond(now), wholeSecond(tomb.stamp.at) + 1)
                if let restored = record.restamped(at: at, by: station) {
                    plan.local.append(.write(restored))
                    plan.local.append(.removeTombstone(id))
                }
            } else {
                plan.local.append(.write(record))
            }
        }
        for case .write(let record) in plan.local {
            for file in record.files where !ours.files.contains(file) && theirs.files.contains(file) {
                plan.filesToPull.insert(file)
            }
        }
        report.conflictsResolved = theirs.copiesResolved + ours.copiesResolved
        report.filesPulled = copy(plan.filesToPull, from: source, to: local)
        try KeyLibraryFiles.ensureLayout(local)
        report.pulled = KeyLibraryFiles.withLock(local) { () -> Int in
            var changed = Set<KeyLibraryRecordRef>()
            let count = apply(plan.local, to: local, changed: &changed)
            if !changed.isEmpty { KeyLibraryFiles.noteChanges(in: local, changed) }
            return count
        }
        report.localChanged = report.pulled > 0 || report.filesPulled > 0 || ours.unreadable > 0
        return report
    }

    // MARK: Checks

    /// Refuses two folders where one is inside the other, or both are one.
    public static func checkSeparate(_ a: URL, _ b: URL) throws {
        let pa = a.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let pb = b.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        if pa.starts(with: pb) || pb.starts(with: pa) { throw SyncError.nested }
    }

    /// The shared folder must exist — it is never created, since a missing
    /// /Volumes/Share means an unmounted share, and creating it would put the
    /// library on the boot disk under the share's name — and must be empty or
    /// hold a library.
    public static func checkUsable(_ shared: URL) throws {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: shared.path, isDirectory: &isDirectory), isDirectory.boolValue,
              let names = try? fm.contentsOfDirectory(atPath: shared.path) else {
            throw SyncError.unreachable(path: shared.path)
        }
        if let version = KeyLibraryFiles.declaredFormatVersion(shared), version > KeyLibraryFiles.formatVersion {
            throw SyncError.newerFormat(version)
        }
        let markers: Set<String> = Set([KeyLibraryFiles.formatFileName, KeyLibraryFiles.v1FileName,
                                        KeyLibraryFiles.tombstonesDirectoryName,
                                        KeyLibraryFiles.certificatesDirectoryName]
                                       + KeyLibraryRecordType.allCases.map(\.directoryName))
        // What Finder, Windows and the cloud clients leave in any folder.
        let ignorable: Set<String> = ["Icon\r", "desktop.ini", "Thumbs.db"]
        let visible = names.filter { !$0.hasPrefix(".") && !ignorable.contains($0) }
        if visible.isEmpty || visible.contains(where: markers.contains) { return }
        throw SyncError.notALibrary(path: shared.path)
    }

    /// Refuses a folder that is no longer the library this station joined.
    ///
    /// When a share drops, macOS can leave an empty /Volumes/Share behind on
    /// the boot disk. An empty folder is a fine place to START a shared
    /// library, which is why `checkUsable` accepts one — but a station that
    /// already joined must not take it for one: it would write the whole
    /// library onto the boot disk under the share's name, report "Synced",
    /// and the real share would remount as /Volumes/Share-1, breaking every
    /// other path into it. So, once joined, a folder without the library's
    /// format marker, or on another volume than the one joined (`volume`,
    /// when it was known), is unreachable.
    public static func checkStillJoined(_ shared: URL, volume: String?) throws {
        guard FileManager.default.fileExists(atPath: shared.appendingPathComponent(KeyLibraryFiles.formatFileName).path)
        else { throw SyncError.unreachable(path: shared.path) }
        if let volume, let current = volumeIdentifier(of: shared), current != volume {
            throw SyncError.unreachable(path: shared.path)
        }
    }

    /// The volume a folder is on, as `checkStillJoined` compares it. Nil
    /// where the file system does not say — some network shares.
    public static func volumeIdentifier(of folder: URL) -> String? {
        try? folder.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }

    // MARK: One side, as read

    /// A record as the sync sees it: who it is, its stamps, its exact bytes —
    /// copied as they are, so fields a later version added survive a pass
    /// through an earlier one — and the files it needs.
    struct Record: Equatable {
        var type: KeyLibraryRecordType
        var stamp: KeyLibraryFiles.Stamp
        var data: Data
        var files: [KeyLibraryContentFile]
        /// The record's `seen`.
        var seen: [String: Date] = [:]
        /// For a site, its devices' certificates — read once, with the record.
        var thumbprints: [String] = []

        func beats(_ other: Record) -> Bool {
            KeyLibraryFiles.wins(stamp, over: other.stamp, tiebreak: { other.data.lexicographicallyPrecedes(data) })
        }

        /// The same record as a new version made from this one, stamped
        /// `date` by `station`, decoded and encoded again; nil if it no
        /// longer decodes.
        func restamped(at date: Date, by station: String) -> Record? {
            func redo<R: KeyLibraryStoredRecord>(_: R.Type) -> Record? {
                guard var value = try? KeyLibraryFiles.makeDecoder().decode(R.self, from: data) else { return nil }
                value.seen = value.seenIncludingItself
                value.updatedAt = date
                value.updatedBy = station
                guard let encoded = try? KeyLibraryFiles.makeEncoder().encode(value) else { return nil }
                return Record(type: type, stamp: .init(id: stamp.id, at: date, by: station),
                              data: encoded, files: files, seen: value.seen, thumbprints: thumbprints)
            }
            switch type {
            case .site: return redo(KeySite.self)
            case .folder: return redo(KeyFolder.self)
            case .dkdm: return redo(ReceivedDKDM.self)
            case .history: return redo(IssuedKeyRecord.self)
            }
        }
    }

    struct Tombstone: Equatable {
        var stamp: KeyLibraryFiles.Stamp
        var data: Data
        /// The tombstone's `seen`; nil when it does not say.
        var seen: [String: Date]?

        /// Whether the deletion was made after seeing this version.
        func covers(_ record: Record) -> Bool {
            KeyLibraryTombstone(id: stamp.id, type: nil, deletedAt: stamp.at, deletedBy: stamp.by, seen: seen)
                .covers(at: record.stamp.at, by: record.stamp.by)
        }

        func beats(_ other: Tombstone) -> Bool {
            KeyLibraryFiles.wins(stamp, over: other.stamp, tiebreak: { other.data.lexicographicallyPrecedes(data) })
        }
    }

    struct Side {
        var records: [UUID: Record] = [:]
        var tombstones: [UUID: Tombstone] = [:]
        /// The certificate and DKDM files present.
        var files: Set<KeyLibraryContentFile> = []
        var copiesResolved = 0
        /// Files that did not decode — set aside, or left in place.
        var unreadable = 0
        /// Records whose file is there but does not decode here. Never
        /// written over: it is most likely a later version's.
        var unreadableIDs: Set<UUID> = []
        var conflictsKept = 0

        /// - Parameters:
        ///   - quarantine: whether undecodable files are moved to
        ///     Unreadable/. Only in a station's own library; see
        ///     `KeyLibraryFiles.scan`.
        ///   - conflictsInto: the library whose Conflicts/ keeps a sync
        ///     client's losing copies; `root` when nil.
        static func read(_ root: URL, quarantine: Bool = true, conflictsInto: URL? = nil) -> Side {
            var side = Side()
            func add<R: KeyLibraryStoredRecord>(_ type: R.Type) {
                let scan = KeyLibraryFiles.scanRecords(R.self, root: root, quarantine: quarantine,
                                                       conflictsRoot: conflictsInto)
                side.copiesResolved += scan.copiesResolved
                side.unreadable += scan.quarantined + scan.leftInPlace
                side.unreadableIDs.formUnion(scan.unreadableIDs)
                side.conflictsKept += scan.conflictsKept
                for (id, item) in scan.items {
                    side.records[id] = Record(type: R.recordType, stamp: item.stamp,
                                              data: item.data, files: item.value.contentFiles,
                                              seen: item.value.seen,
                                              thumbprints: (item.value as? KeySite)?.thumbprints ?? [])
                }
            }
            add(KeySite.self)
            add(KeyFolder.self)
            add(ReceivedDKDM.self)
            add(IssuedKeyRecord.self)
            let tombs = KeyLibraryFiles.scanTombstones(root: root, quarantine: quarantine)
            side.copiesResolved += tombs.copiesResolved
            side.unreadable += tombs.quarantined + tombs.leftInPlace
            for (id, item) in tombs.items {
                side.tombstones[id] = Tombstone(stamp: item.stamp, data: item.data, seen: item.value.seen)
            }
            for (dir, ext) in [(KeyLibraryFiles.certificatesDirectoryName, "pem"),
                               (KeyLibraryRecordType.dkdm.directoryName, "xml")] {
                let names = (try? FileManager.default.contentsOfDirectory(
                    atPath: root.appendingPathComponent(dir, isDirectory: true).path)) ?? []
                for name in names where !name.hasPrefix(".") && name.lowercased().hasSuffix(".\(ext)") {
                    side.files.insert(KeyLibraryContentFile(directory: dir, name: name))
                }
            }
            return side
        }
    }

    // MARK: What to change

    enum Operation {
        case write(Record)
        /// Remove the record, unless the file now holds a version edited
        /// after `deletedAt`.
        case delete(UUID, KeyLibraryRecordType, deletedAt: Date)
        case writeTombstone(UUID, Tombstone)
        case removeTombstone(UUID)
    }

    struct Plan {
        var local: [Operation] = []
        var shared: [Operation] = []
        var filesToPull: Set<KeyLibraryContentFile> = []
        var filesToPush: Set<KeyLibraryContentFile> = []
        /// Losing versions to keep in this station's Conflicts/ before they
        /// are replaced.
        var keep: [Record] = []

        /// Decides every record in the union of the two sides by the same
        /// rule the files layer applies to conflict copies, then the
        /// tombstones, then which files each side is missing.
        ///
        /// When the two versions of a record were made at the same time —
        /// neither station had seen the other's — the newer still decides,
        /// but the older is kept in Conflicts/, and a site takes the screens
        /// of both (`KeySite.merging`), stamped by `station` as a new version
        /// that beats both.
        ///
        /// A deletion outweighs only the versions it was made after seeing.
        /// A version made at the same time at another station — the screens
        /// it imported while this one deleted the site — brings the record
        /// back, stamped after the deletion so every station agrees, exactly
        /// as an edit made after the deletion does.
        ///
        /// Last, a certificate that two surviving sites both hold — one
        /// station moved a projector while another edited the site it came
        /// from — stays only in the site whose version is newest.
        static func reconciling(_ ours: Side, _ theirs: Side, station: String = "") -> Plan {
            var plan = Plan()

            var tombs: [UUID: Tombstone] = ours.tombstones
            for (id, t) in theirs.tombstones {
                if let mine = tombs[id], !t.beats(mine) { continue }
                tombs[id] = t
            }

            // Which version of each record stands, before anything is merged.
            struct Standing {
                var a: Record?
                var b: Record?
                var winner: Record
                /// The other version, when it differs from the winner.
                var loser: Record?
                /// Made by this pass, not read from either side.
                var isNew = false
            }
            var standing: [UUID: Standing] = [:]
            var resurrected: Set<UUID> = []
            for id in Set(ours.records.keys).union(theirs.records.keys) {
                let a = ours.records[id], b = theirs.records[id]
                guard let picked = pick(a, b) else { continue }
                if let tomb = tombs[id], picked.stamp.at <= tomb.stamp.at {
                    let missed = [a, b].compactMap { $0 }.filter { !tomb.covers($0) }
                    guard let base = missed.dropFirst().reduce(missed.first, { best, next in
                              best.map { next.beats($0) ? next : $0 } }),
                          let revived = base.restamped(
                              at: wholeSecond(max(base.stamp.at, tomb.stamp.at)).addingTimeInterval(1),
                              by: station)
                    else {
                        if a != nil { plan.local.append(.delete(id, picked.type, deletedAt: tomb.stamp.at)) }
                        if b != nil { plan.shared.append(.delete(id, picked.type, deletedAt: tomb.stamp.at)) }
                        continue
                    }
                    resurrected.insert(id)
                    if ours.tombstones[id] != nil { plan.local.append(.removeTombstone(id)) }
                    if theirs.tombstones[id] != nil { plan.shared.append(.removeTombstone(id)) }
                    let other = missed.first { $0.data != base.data }
                    standing[id] = Standing(a: a, b: b, winner: revived, loser: other, isNew: true)
                    continue
                }
                if tombs[id] != nil {
                    // Edited after it was deleted: it comes back, everywhere.
                    resurrected.insert(id)
                    if ours.tombstones[id] != nil { plan.local.append(.removeTombstone(id)) }
                    if theirs.tombstones[id] != nil { plan.shared.append(.removeTombstone(id)) }
                }
                var loser: Record?
                if let a, let b, a.data != b.data { loser = picked.data == b.data ? a : b }
                standing[id] = Standing(a: a, b: b, winner: picked, loser: loser)
            }

            // The certificates each standing site holds, for the merges.
            var owners: [String: Set<UUID>] = [:]
            for (id, s) in standing where s.winner.type == .site {
                for thumbprint in Self.thumbprints(of: s.winner) { owners[thumbprint, default: []].insert(id) }
            }

            for (id, s) in standing {
                guard let loser = s.loser else { continue }
                let elsewhere = s.winner.type == .site
                    ? Set(owners.filter { !$0.value.subtracting([id]).isEmpty }.keys) : []
                let settled = settle(winner: s.winner, loser: loser, station: station,
                                     thumbprintsElsewhere: elsewhere)
                if settled.keepLoser { plan.keep.append(loser) }
                if let merged = settled.merged {
                    standing[id]?.winner = merged
                    standing[id]?.isNew = true
                }
            }

            for (id, fixed) in withoutDuplicateCertificates(standing.mapValues { ($0.winner, $0.isNew) },
                                                            station: station) {
                standing[id]?.winner = fixed
            }

            var live: [Record] = []
            for (id, s) in standing {
                if s.a?.data != s.winner.data { plan.local.append(.write(s.winner)) }
                if s.b?.data != s.winner.data, !theirs.unreadableIDs.contains(id) {
                    plan.shared.append(.write(s.winner))
                }
                live.append(s.winner)
            }

            for (id, tomb) in tombs where !resurrected.contains(id) {
                if ours.tombstones[id]?.data != tomb.data { plan.local.append(.writeTombstone(id, tomb)) }
                if theirs.tombstones[id]?.data != tomb.data { plan.shared.append(.writeTombstone(id, tomb)) }
            }

            // Only files a surviving record names are carried across. One
            // nothing names any more is left for each station to remove in
            // its own time (KeyLibraryFiles.removeUnusedFiles); copying it
            // back would undo that every pass.
            for record in live {
                for file in record.files {
                    let mine = ours.files.contains(file), yours = theirs.files.contains(file)
                    if !mine && yours { plan.filesToPull.insert(file) }
                    if mine && !yours { plan.filesToPush.insert(file) }
                }
            }
            return plan
        }

        static func thumbprints(of site: Record) -> [String] { site.thumbprints }

        /// The site versions to write instead, so that no certificate is in
        /// two sites: each one stays in the site whose version wins, and the
        /// others lose that screen in a new version stamped by `station` —
        /// or, for a version this pass made itself (`isNew`), in that one.
        ///
        /// The address book assumes one site per projector — the import
        /// checks it, and issuing to both would send two KDMs for one screen
        /// — and only a concurrent move or import across two stations can
        /// break that. Keeping the newer site's claim may undo a move; the
        /// projector is then visibly back where it was, never in two places.
        static func withoutDuplicateCertificates(_ winners: [UUID: (record: Record, isNew: Bool)],
                                                 station: String) -> [UUID: Record] {
            var holders: [String: [UUID]] = [:]
            for (id, w) in winners where w.record.type == .site {
                for thumbprint in Set(thumbprints(of: w.record)) { holders[thumbprint, default: []].append(id) }
            }
            var drop: [UUID: Set<String>] = [:]
            for (thumbprint, ids) in holders where ids.count > 1 {
                let sorted = ids.sorted { winners[$0]!.record.beats(winners[$1]!.record) }
                for id in sorted.dropFirst() { drop[id, default: []].insert(thumbprint) }
            }
            var out: [UUID: Record] = [:]
            let decoder = KeyLibraryFiles.makeDecoder(), encoder = KeyLibraryFiles.makeEncoder()
            for (id, thumbprints) in drop {
                guard let (record, isNew) = winners[id],
                      var site = try? decoder.decode(KeySite.self, from: record.data) else { continue }
                site.devices.removeAll { thumbprints.contains($0.certificate.thumbprint) }
                if !isNew {
                    site.seen = site.seenIncludingItself
                    site.updatedAt = wholeSecond(site.updatedAt).addingTimeInterval(1)
                    site.updatedBy = station
                }
                guard let data = try? encoder.encode(site) else { continue }
                out[id] = Record(type: .site, stamp: .init(id: id, at: site.updatedAt, by: site.updatedBy),
                                 data: data, files: site.contentFiles, seen: site.seen,
                                 thumbprints: site.thumbprints)
            }
            return out
        }

        /// Whether the losing version was made without seeing the winner,
        /// and the two as one when the record knows how to combine them.
        static func settle(winner: Record, loser: Record, station: String,
                           thumbprintsElsewhere: Set<String> = []) -> (merged: Record?, keepLoser: Bool) {
            switch winner.type {
            case .site: return settle(KeySite.self, winner: winner, loser: loser, station: station,
                                      thumbprintsElsewhere: thumbprintsElsewhere)
            case .folder: return settle(KeyFolder.self, winner: winner, loser: loser, station: station,
                                        thumbprintsElsewhere: [])
            case .dkdm: return settle(ReceivedDKDM.self, winner: winner, loser: loser, station: station,
                                      thumbprintsElsewhere: [])
            case .history: return settle(IssuedKeyRecord.self, winner: winner, loser: loser, station: station,
                                         thumbprintsElsewhere: [])
            }
        }

        private static func settle<R: KeyLibraryStoredRecord>(_: R.Type, winner: Record, loser: Record,
                                                               station: String,
                                                               thumbprintsElsewhere: Set<String>)
        -> (merged: Record?, keepLoser: Bool) {
            let decoder = KeyLibraryFiles.makeDecoder()
            guard let w = try? decoder.decode(R.self, from: winner.data),
                  let l = try? decoder.decode(R.self, from: loser.data),
                  l.holdsChangesMissing(from: w) else { return (nil, false) }
            guard var merged = R.merging(w, l, thumbprintsElsewhere: thumbprintsElsewhere) else { return (nil, true) }
            // Later than both, and having seen both: a station that holds
            // either one takes this on its next pass, and neither counts as
            // made without seeing it. An edit typed at this station while
            // the pass ran has not seen THIS version, though, even if it is
            // stamped later by the same station — its `seen` says so, and
            // the next pass merges again rather than dropping these screens.
            let at = wholeSecond(max(w.updatedAt, l.updatedAt)).addingTimeInterval(1)
            merged.seen = KeyLibraryVersions.union(w.seenIncludingItself, l.seenIncludingItself)
            merged.updatedAt = at
            merged.updatedBy = station
            guard let data = try? KeyLibraryFiles.makeEncoder().encode(merged) else { return (nil, true) }
            return (Record(type: winner.type, stamp: .init(id: w.id, at: at, by: station),
                           data: data, files: merged.contentFiles, seen: merged.seen,
                           thumbprints: (merged as? KeySite)?.thumbprints ?? []), true)
        }

        private static func pick(_ a: Record?, _ b: Record?) -> Record? {
            switch (a, b) {
            case let (a?, b?): return b.beats(a) ? b : a
            case let (a?, nil): return a
            case let (nil, b?): return b
            case (nil, nil): return nil
            }
        }
    }

    // MARK: Applying

    /// Applies a side's operations, each after re-reading what it replaces.
    /// Returns how many records it wrote or removed.
    static func apply(_ operations: [Operation], to root: URL) -> Int {
        var changed = Set<KeyLibraryRecordRef>()
        return apply(operations, to: root, changed: &changed)
    }

    /// The same, collecting which records were written or removed.
    static func apply(_ operations: [Operation], to root: URL, changed refs: inout Set<KeyLibraryRecordRef>) -> Int {
        let fm = FileManager.default
        let decoder = KeyLibraryFiles.makeDecoder()
        var changed = 0

        func current(_ url: URL) -> (stamp: KeyLibraryFiles.Stamp, data: Data)? {
            guard let data = try? Data(contentsOf: url), !data.isEmpty,
                  let envelope = try? decoder.decode(Envelope.self, from: data) else { return nil }
            return (KeyLibraryFiles.Stamp(id: envelope.id, at: envelope.updatedAt ?? envelope.deletedAt ?? .distantPast,
                                          by: envelope.updatedBy ?? envelope.deletedBy ?? ""), data)
        }

        for operation in operations {
            switch operation {
            case .write(let record):
                let url = KeyLibraryFiles.recordURL(record.stamp.id, record.type, in: root)
                if let now = current(url) {
                    let existing = Record(type: record.type, stamp: now.stamp, data: now.data, files: [])
                    if existing.data == record.data || existing.beats(record) { continue }
                }
                if (try? record.data.write(to: url, options: .atomic)) != nil {
                    changed += 1
                    refs.insert(KeyLibraryRecordRef(record.type, record.stamp.id))
                }

            case .delete(let id, let type, let deletedAt):
                let url = KeyLibraryFiles.recordURL(id, type, in: root)
                guard let now = current(url) else { continue }
                if now.stamp.at > deletedAt { continue }
                if (try? fm.removeItem(at: url)) != nil {
                    changed += 1
                    refs.insert(KeyLibraryRecordRef(type, id))
                }

            case .writeTombstone(let id, let tomb):
                let url = KeyLibraryFiles.tombstoneURL(id, in: root)
                if let now = current(url) {
                    let existing = Tombstone(stamp: now.stamp, data: now.data)
                    if existing.data == tomb.data || existing.beats(tomb) { continue }
                }
                try? tomb.data.write(to: url, options: .atomic)

            case .removeTombstone(let id):
                try? fm.removeItem(at: KeyLibraryFiles.tombstoneURL(id, in: root))
            }
        }
        return changed
    }

    /// Keeps losing versions in a side's Conflicts/. Returns how many were
    /// newly kept.
    static func keep(_ records: [Record], in root: URL) -> Int {
        records.filter {
            KeyLibraryFiles.keepConflict($0.data, stamp: $0.stamp, directory: $0.type.directoryName, root: root)
        }.count
    }

    /// Just the stamps of a record or tombstone file.
    private struct Envelope: Decodable {
        var id: UUID
        var updatedAt: Date?
        var updatedBy: String?
        var deletedAt: Date?
        var deletedBy: String?
    }

    /// Copies content files that are missing on the destination. They are
    /// named by what is in them, so one that is already there is never
    /// replaced; each arrives under a temporary name and is renamed into
    /// place, so a half-copied certificate is never seen under its real name.
    static func copy(_ files: Set<KeyLibraryContentFile>, from source: URL, to destination: URL) -> Int {
        let fm = FileManager.default
        var copied = 0
        for file in files.sorted(by: { ($0.directory, $0.name) < ($1.directory, $1.name) }) {
            let from = source.appendingPathComponent(file.directory, isDirectory: true).appendingPathComponent(file.name)
            let dir = destination.appendingPathComponent(file.directory, isDirectory: true)
            let to = dir.appendingPathComponent(file.name)
            guard !fm.fileExists(atPath: to.path), fm.fileExists(atPath: from.path) else { continue }
            let partial = dir.appendingPathComponent(".\(file.name).\(UUID().uuidString.prefix(8)).partial")
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                try fm.copyItem(at: from, to: partial)
                // A copy is a new arrival here: the grace period before an
                // unused file may be removed counts from now, not from when
                // another station first received it.
                try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: partial.path)
                try fm.moveItem(at: partial, to: to)
                copied += 1
            } catch {
                try? fm.removeItem(at: partial)
            }
        }
        return copied
    }

    static func wholeSecond(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }
}
