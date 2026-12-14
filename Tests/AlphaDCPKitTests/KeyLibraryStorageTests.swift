import XCTest
@testable import AlphaDCPKit

/// The library on disk, one file per record: the layout, the migration from
/// 1.3.1's single file, the copies sync clients leave behind, files that do
/// not decode, deletions, and the files nothing refers to any more.
@MainActor
final class KeyLibraryStorageTests: XCTestCase {

    private var work: URL!
    private var root: URL!
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private let fm = FileManager.default

    override func setUpWithError() throws {
        work = fm.temporaryDirectory
            .appendingPathComponent("KeyLibraryStorageTests-\(UUID().uuidString)", isDirectory: true)
        root = work.appendingPathComponent("lib", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: work)
    }

    private func makeStore(station: String = "Station A") -> KeyLibraryStore {
        let store = KeyLibraryStore(root: root, station: station)
        store.now = { [unowned self] in self.clock }
        return store
    }

    private func device(_ name: String, file: String = "\(UUID().uuidString).pem") -> KeyDevice {
        // Whole seconds: the file format keeps no more, and a test comparing
        // a reloaded library with the one in memory must not trip on that.
        KeyDevice(name: name, certificateFile: file, originalFilename: "cert.pem",
                  certificate: CertificateInfo(commonName: "SM.Test.\(name)", thumbprint: UUID().uuidString),
                  added: clock)
    }

    private func file(_ type: KeyLibraryRecordType, _ id: UUID) -> URL {
        root.appendingPathComponent(type.directoryName).appendingPathComponent("\(id.uuidString).json")
    }

    private func encode<T: Encodable>(_ value: T) throws -> Data {
        try KeyLibraryFiles.makeEncoder().encode(value)
    }

    private func history(_ title: String) -> IssuedKeyRecord {
        IssuedKeyRecord(issued: clock, kind: .kdm, contentTitle: title, sourceName: "a.dcpdig",
                        siteName: "Prisma", deviceName: "Salle 1",
                        notBefore: clock, notAfter: clock.addingTimeInterval(86_400), files: [])
    }

    private func dkdm(_ title: String) -> ReceivedDKDM {
        ReceivedDKDM(file: "\(UUID().uuidString.prefix(16)).xml", originalFilename: "dkdm.xml",
                     contentTitle: title, cplID: UUID(), notBefore: clock,
                     notAfter: clock.addingTimeInterval(86_400), keyCount: 2,
                     recipientSubject: "CN=us", received: clock, contentHash: UUID().uuidString)
    }

    // MARK: Layout

    func testEveryRecordIsItsOwnFile() throws {
        let store = makeStore()
        let folder = try store.createFolder(name: "Belgium", kind: .cinema)
        let site = KeySite(name: "Prisma", devices: [device("Salle 1")], folderID: folder.id)
        try store.upsert(site)
        try store.record([history("Film")])

        XCTAssertTrue(fm.fileExists(atPath: file(.site, site.id).path))
        XCTAssertTrue(fm.fileExists(atPath: file(.folder, folder.id).path))
        XCTAssertTrue(fm.fileExists(atPath: file(.history, store.library.history[0].id).path))
        XCTAssertEqual(KeyLibraryFiles.declaredFormatVersion(root), 2)
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("KeyLibrary.json").path),
                       "no single-file library is written any more")

        let reopened = KeyLibraryStore(root: root, station: "Station B")
        XCTAssertEqual(reopened.library.sites, store.library.sites)
        XCTAssertEqual(reopened.library.folders, store.library.folders)
        XCTAssertEqual(reopened.library.history, store.library.history)
    }

    func testAChangeWritesOnlyTheRecordsThatChanged() throws {
        let store = makeStore()
        let a = KeySite(name: "Prisma"), b = KeySite(name: "Folio")
        try store.upsert(a)
        try store.upsert(b)

        // Another station's newer Folio, pulled into the folder by a sync
        // the store has not reloaded since.
        var pulled = try XCTUnwrap(store.library.site(id: b.id))
        pulled.city = "Riverside"
        pulled.updatedAt = clock.addingTimeInterval(60)
        pulled.updatedBy = "Station B"
        try encode(pulled).write(to: file(.site, b.id))

        clock += 120
        var edited = try XCTUnwrap(store.library.site(id: a.id))
        edited.city = "Bruxelles"
        try store.upsert(edited)

        let onDisk = try KeyLibraryFiles.makeDecoder().decode(KeySite.self, from: Data(contentsOf: file(.site, b.id)))
        XCTAssertEqual(onDisk.city, "Riverside", "an edit to Prisma leaves Folio's file alone")
        store.reload()
        XCTAssertEqual(store.library.site(id: b.id)?.city, "Riverside")
        XCTAssertEqual(store.library.site(id: a.id)?.city, "Bruxelles")
    }

    func testEveryChangeMovesTheRevisionAndAReloadDoesNot() throws {
        let store = makeStore()
        XCTAssertEqual(store.revision, 0)
        try store.upsert(KeySite(name: "Prisma"))
        XCTAssertEqual(store.revision, 1)
        store.reload()
        XCTAssertEqual(store.revision, 1)
    }

    // MARK: Deletions

    func testADeletionLeavesATombstone() throws {
        let store = makeStore()
        let site = KeySite(name: "Prisma")
        try store.upsert(site)
        clock += 60

        try store.removeSite(id: site.id)

        XCTAssertFalse(fm.fileExists(atPath: file(.site, site.id).path))
        let tomb = try KeyLibraryFiles.makeDecoder().decode(
            KeyLibraryTombstone.self,
            from: Data(contentsOf: root.appendingPathComponent("Tombstones/\(site.id.uuidString).json")))
        XCTAssertEqual(tomb.type, .site)
        XCTAssertEqual(tomb.deletedAt, clock)
        XCTAssertEqual(tomb.deletedBy, "Station A")
    }

    func testATombstoneBuriesOlderVersionsAndYieldsToALaterEdit() throws {
        let store = makeStore()
        let old = KeySite(name: "Old")
        let edited = KeySite(name: "Edited")
        try store.upsert(old)
        try store.upsert(edited)

        let tombs = root.appendingPathComponent("Tombstones")
        // Deleted elsewhere a minute after both were written; Edited was
        // changed again here two minutes after that.
        for id in [old.id, edited.id] {
            try encode(KeyLibraryTombstone(id: id, type: .site, deletedAt: clock + 60, deletedBy: "Station B"))
                .write(to: tombs.appendingPathComponent("\(id.uuidString).json"))
        }
        var later = try XCTUnwrap(store.library.site(id: edited.id))
        later.updatedAt = clock + 180
        try encode(later).write(to: file(.site, edited.id))

        store.reload()

        XCTAssertNil(store.library.site(id: old.id))
        XCTAssertFalse(fm.fileExists(atPath: file(.site, old.id).path))
        XCTAssertNotNil(store.library.site(id: edited.id), "edited after the deletion: it comes back")
        XCTAssertFalse(fm.fileExists(atPath: tombs.appendingPathComponent("\(edited.id.uuidString).json").path))
        XCTAssertTrue(fm.fileExists(atPath: tombs.appendingPathComponent("\(old.id.uuidString).json").path))
    }

    func testATombstoneIsForgottenAfter180Days() throws {
        let store = makeStore()
        let site = KeySite(name: "Prisma")
        try store.upsert(site)
        try store.removeSite(id: site.id)
        let tomb = root.appendingPathComponent("Tombstones/\(site.id.uuidString).json")

        clock += 179 * 86_400
        store.reload()
        XCTAssertTrue(fm.fileExists(atPath: tomb.path))

        clock += 2 * 86_400
        store.reload()
        XCTAssertFalse(fm.fileExists(atPath: tomb.path))
    }

    // MARK: Migrating 1.3.1

    private func writeV1(sites: [KeySite], history: [IssuedKeyRecord] = [], dkdms: [ReceivedDKDM] = [],
                         modified: Date) throws -> URL {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let v1 = root.appendingPathComponent("KeyLibrary.json")
        try encode(KeyLibrary(sites: sites, receivedDKDMs: dkdms, history: history)).write(to: v1)
        try fm.setAttributes([.modificationDate: modified], ofItemAtPath: v1.path)
        return v1
    }

    func testA131LibraryBecomesRecordsStampedWithItsDateAndThisStation() throws {
        let modified = Date(timeIntervalSince1970: 1_790_000_000)
        let sites = [KeySite(name: "Prisma", devices: [device("Salle 1")]), KeySite(kind: .facility, name: "Lab")]
        let v1 = try writeV1(sites: sites, history: [history("Film")], dkdms: [dkdm("Film")], modified: modified)

        let store = makeStore(station: "Booth Mac")

        XCTAssertEqual(Set(store.library.sites.map(\.name)), ["Prisma", "Lab"])
        XCTAssertEqual(store.library.history.count, 1)
        XCTAssertEqual(store.library.receivedDKDMs.count, 1)
        for site in store.library.sites {
            XCTAssertEqual(site.updatedAt, modified)
            XCTAssertEqual(site.updatedBy, "Booth Mac")
            XCTAssertTrue(fm.fileExists(atPath: file(.site, site.id).path))
        }
        XCTAssertEqual(store.library.history[0].updatedAt, modified)
        XCTAssertFalse(fm.fileExists(atPath: v1.path))
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("KeyLibrary-v1-migrated.json").path),
                      "the old file is kept, renamed")
        XCTAssertEqual(KeyLibraryFiles.declaredFormatVersion(root), 2)
    }

    func testAMigrationInterruptedBeforeTheRenameRunsAgainAndChangesNothing() throws {
        let sites = [KeySite(name: "Prisma"), KeySite(name: "Folio")]
        _ = try writeV1(sites: sites, modified: clock - 3_600)
        let store = makeStore()
        let migrated = root.appendingPathComponent("KeyLibrary-v1-migrated.json")
        let prisma = try XCTUnwrap(store.library.sites.first { $0.name == "Prisma" })
        let folio = try XCTUnwrap(store.library.sites.first { $0.name == "Folio" })
        let folioBytes = try Data(contentsOf: file(.site, folio.id))

        // An edit made after migrating, then the state a crash between the
        // records and the rename leaves: the old file still there.
        var edited = prisma
        edited.city = "Bruxelles"
        try store.upsert(edited)
        try fm.copyItem(at: migrated, to: root.appendingPathComponent("KeyLibrary.json"))

        let again = makeStore()
        XCTAssertEqual(again.library.sites.count, 2, "no duplicates")
        XCTAssertEqual(again.library.site(id: prisma.id)?.city, "Bruxelles", "the newer edit is kept")
        XCTAssertEqual(try Data(contentsOf: file(.site, folio.id)), folioBytes, "rewritten identically, if at all")
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("KeyLibrary.json").path))
        let asides = try fm.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("KeyLibrary-v1-migrated") }
        XCTAssertEqual(asides.count, 2, "both copies kept: \(asides)")
    }

    func testAMigrationInterruptedHalfwayThroughTheRecordsLosesNothing() throws {
        let sites = (1...5).map { KeySite(name: "Cinema \($0)") }
        let v1 = try writeV1(sites: sites, modified: clock - 3_600)
        let v1Data = try Data(contentsOf: v1)
        _ = makeStore()

        // As if the process had died after writing two of the five records.
        for site in sites.dropFirst(2) { try fm.removeItem(at: file(.site, site.id)) }
        try fm.removeItem(at: root.appendingPathComponent("KeyLibrary.format"))
        try fm.removeItem(at: root.appendingPathComponent("KeyLibrary-v1-migrated.json"))
        try v1Data.write(to: v1)

        let store = makeStore()
        XCTAssertEqual(Set(store.library.sites.map(\.id)), Set(sites.map(\.id)))
        XCTAssertEqual(KeyLibraryFiles.declaredFormatVersion(root), 2)
    }

    func testAnUnreadable131LibraryIsStillSetAside() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: root.appendingPathComponent("KeyLibrary.json"))

        let store = makeStore()
        XCTAssertTrue(store.library.sites.isEmpty)
        try store.upsert(KeySite(name: "New"))

        let names = try fm.contentsOfDirectory(atPath: root.path)
        XCTAssertTrue(names.contains { $0.hasPrefix("KeyLibrary-unreadable-") }, "\(names)")
        XCTAssertEqual(makeStore().library.sites.map(\.name), ["New"])
    }

    // MARK: Copies left by sync clients

    /// The names Dropbox, Nextcloud, Google Drive and Syncthing give the
    /// second version of a file.
    private func conflictNames(_ id: UUID) -> [String] {
        let u = id.uuidString
        return ["\(u) (Studio's conflicted copy 2026-11-09).json",
                "\(u) (conflicted copy 2026-11-09 101500).json",
                "\(u) (1).json",
                "\(u).sync-conflict-20261109-101500-ABCDEFG.json"]
    }

    func testANewerConflictCopyWinsUnderEverySyncClientsNaming() throws {
        for name in conflictNames(UUID()).indices {
            try? fm.removeItem(at: root)
            let store = makeStore()
            let site = KeySite(name: "Prisma")
            try store.upsert(site)

            var newer = try XCTUnwrap(store.library.site(id: site.id))
            newer.city = "Bruxelles"
            newer.updatedAt = clock + 60
            newer.updatedBy = "Station B"
            let copyName = conflictNames(site.id)[name]
            try encode(newer).write(to: root.appendingPathComponent("Sites/\(copyName)"))

            store.reload()

            XCTAssertEqual(store.library.sites.count, 1, copyName)
            XCTAssertEqual(store.library.sites.first?.city, "Bruxelles", copyName)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.appendingPathComponent("Sites").path),
                           ["\(site.id.uuidString).json"], "the copy is merged away: \(copyName)")
            let canonical = try KeyLibraryFiles.makeDecoder().decode(KeySite.self, from: Data(contentsOf: file(.site, site.id)))
            XCTAssertEqual(canonical.city, "Bruxelles")
        }
    }

    func testAnOlderConflictCopyIsDropped() throws {
        let store = makeStore()
        let site = KeySite(name: "Prisma")
        try store.upsert(site)
        var older = try XCTUnwrap(store.library.site(id: site.id))
        older.name = "Old Prisma"
        older.updatedAt = clock - 60
        try encode(older).write(to: root.appendingPathComponent("Sites/\(conflictNames(site.id)[0])"))

        store.reload()

        XCTAssertEqual(store.library.sites.map(\.name), ["Prisma"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.appendingPathComponent("Sites").path),
                       ["\(site.id.uuidString).json"])
    }

    func testTwoVersionsStampedInTheSameSecondAreDecidedTheSameWayEverywhere() throws {
        let store = makeStore()
        let site = KeySite(name: "Prisma")
        try store.upsert(site)
        var fromZ = try XCTUnwrap(store.library.site(id: site.id))
        fromZ.city = "Zebra's"
        fromZ.updatedBy = "Station Z"
        try encode(fromZ).write(to: root.appendingPathComponent("Sites/\(conflictNames(site.id)[2])"))

        store.reload()
        XCTAssertEqual(store.library.sites.first?.city, "Zebra's", "same second: the greater station name")
    }

    // MARK: Files that do not decode

    func testAnUnreadableRecordIsSetAsideAndNeverBlocksTheRest() throws {
        let store = makeStore()
        let site = KeySite(name: "Prisma")
        try store.upsert(site)
        let sites = root.appendingPathComponent("Sites")
        try Data("{ half a record".utf8).write(to: sites.appendingPathComponent("broken.json"))
        try Data("AppleDouble".utf8).write(to: sites.appendingPathComponent("._\(site.id.uuidString).json"))
        try Data("in flight".utf8).write(to: sites.appendingPathComponent("notes.txt"))
        try Data().write(to: sites.appendingPathComponent("arriving.json"))

        store.reload()

        XCTAssertEqual(store.library.sites.map(\.name), ["Prisma"])
        let aside = root.appendingPathComponent("Unreadable/Sites-broken.json")
        XCTAssertEqual(try String(contentsOf: aside, encoding: .utf8), "{ half a record", "moved, never deleted")
        XCTAssertFalse(fm.fileExists(atPath: sites.appendingPathComponent("broken.json").path))
        XCTAssertTrue(fm.fileExists(atPath: sites.appendingPathComponent("._\(site.id.uuidString).json").path),
                      "dot files are not records")
        XCTAssertTrue(fm.fileExists(atPath: sites.appendingPathComponent("arriving.json").path),
                      "an empty file is a file still being written: left alone")
    }

    // MARK: Files nothing refers to

    func testARemovedDKDMsFileGoesOnlyOnceItIsAMonthOld() throws {
        let store = makeStore()
        store.now = { Date() }   // file ages are measured against real modification dates
        let source = work.appendingPathComponent("dkdm.xml")
        try Data("<DKDM/>".utf8).write(to: source)
        let (record, _) = try store.addReceivedDKDM(at: source) { _ in
            .init(contentTitle: "Film", cplID: UUID(), notBefore: Date(),
                  notAfter: Date().addingTimeInterval(86_400), keyCount: 1, recipientSubject: "CN=us")
        }
        let xml = store.fileURL(for: record)

        try store.removeReceivedDKDM(id: record.id)
        XCTAssertTrue(fm.fileExists(atPath: xml.path))

        store.now = { Date().addingTimeInterval(31 * 86_400) }
        store.reload()
        XCTAssertFalse(fm.fileExists(atPath: xml.path), "swept on reload once past the grace period")
    }

    func testAFileARecordStillNamesIsNeverRemoved() throws {
        let store = makeStore()
        let site = KeySite(name: "Prisma", devices: [device("Salle 1", file: "used.pem")])
        try store.upsert(site)
        let certs = root.appendingPathComponent("Certificates")
        try fm.createDirectory(at: certs, withIntermediateDirectories: true)
        for name in ["used.pem", "unused.pem"] {
            let url = certs.appendingPathComponent(name)
            try Data("cert".utf8).write(to: url)
            try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-400 * 86_400)], ofItemAtPath: url.path)
        }
        store.now = { Date() }

        XCTAssertEqual(store.removeUnusedFiles(), ["unused.pem"])
        XCTAssertTrue(fm.fileExists(atPath: certs.appendingPathComponent("used.pem").path))
    }
}
