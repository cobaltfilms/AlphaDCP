import XCTest
@testable import AlphaDCPKit

/// What several stations sharing one library do at the same time, and the
/// ways that used to lose something without a trace: an old backup restored
/// on a new Mac, a deletion racing an import, a third station's offline
/// edit, two Macs with one name, a merge racing a local edit, a move racing
/// an edit, a write cut short, and a record that names a file outside its
/// folder.
@MainActor
final class KeyLibraryConcurrencyTests: XCTestCase {

    private var work: URL!
    private var shared: URL!
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private let fm = FileManager.default

    override func setUpWithError() throws {
        work = fm.temporaryDirectory
            .appendingPathComponent("KeyLibraryConcurrencyTests-\(UUID().uuidString)", isDirectory: true)
        shared = work.appendingPathComponent("Shared", isDirectory: true)
        try fm.createDirectory(at: shared, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: work)
    }

    private func station(_ name: String, identifier: String? = nil) -> KeyLibraryStore {
        let store = KeyLibraryStore(root: work.appendingPathComponent(name, isDirectory: true),
                                    station: identifier ?? name)
        store.now = { [unowned self] in self.clock }
        return store
    }

    @discardableResult
    private func sync(_ store: KeyLibraryStore) throws -> KeyLibrarySync.SyncReport {
        let report = try KeyLibrarySync.reconcile(local: store.root, shared: shared, station: store.station, now: clock)
        if report.localChanged { store.reload() }
        return report
    }

    private func device(_ name: String, in store: KeyLibraryStore) throws -> KeyDevice {
        let file = "\(UUID().uuidString.lowercased()).pem"
        let certs = store.root.appendingPathComponent("Certificates")
        try fm.createDirectory(at: certs, withIntermediateDirectories: true)
        try Data("-----BEGIN CERTIFICATE-----\n\(name)\n-----END CERTIFICATE-----\n".utf8)
            .write(to: certs.appendingPathComponent(file))
        return KeyDevice(name: name, certificateFile: file, originalFilename: "cert.pem",
                         certificate: CertificateInfo(commonName: "SM.Test.\(name)", thumbprint: UUID().uuidString))
    }

    private func edit(_ store: KeyLibraryStore, _ id: UUID, _ change: (inout KeySite) -> Void) throws {
        try store.updateSite(id: id, change)
    }

    private func screens(_ store: KeyLibraryStore, _ id: UUID) -> [String] {
        (store.library.site(id: id)?.devices.map(\.name) ?? []).sorted()
    }

    // MARK: A backup restored on a new Mac

    /// The booth Mac dies; on its replacement the operator restores last
    /// week's backup, then joins the shared folder. Last week's versions
    /// must not beat what every station did since, nor undo a deletion.
    func testAnOldBackupRestoredOnANewMacDoesNotOverrideTheSharedLibrary() throws {
        let a = station("Station A")
        let prisma = KeySite(name: "Prisma", email: "old@prisma.example")
        let folio = KeySite(name: "Folio")
        try a.upsert(prisma)
        try a.upsert(folio)
        try sync(a)
        let backedUp = try XCTUnwrap(a.library.site(id: prisma.id)).updatedAt
        let zip = try KeyLibraryBackup.makeBackup(of: a.root, into: work.appendingPathComponent("Backups"),
                                                  station: a.station, date: clock)

        clock += 7 * 86_400
        try edit(a, prisma.id) { $0.email = "new@prisma.example" }
        try a.removeSite(id: folio.id)
        try sync(a)

        clock += 86_400
        let fresh = station("Replacement Mac")
        try KeyLibraryBackup.restore(from: zip, mergingInto: fresh.root, station: fresh.station, now: clock)
        fresh.reload()
        XCTAssertEqual(fresh.library.site(id: prisma.id)?.email, "old@prisma.example", "restored as it was")
        XCTAssertEqual(fresh.library.site(id: prisma.id)?.updatedAt, backedUp,
                       "with the stamps it had, not stamped now")

        try sync(fresh)
        try sync(a)

        for store in [a, fresh] {
            XCTAssertEqual(store.library.site(id: prisma.id)?.email, "new@prisma.example", store.station)
            XCTAssertNil(store.library.site(id: folio.id), "the deletion made since stands at \(store.station)")
        }
    }

    // MARK: A deletion racing an edit it never saw

    /// B imports a projector into a cinema; A, which has not pulled it yet,
    /// deletes the cinema seconds later. The two were made at the same time:
    /// the projector is not erased everywhere — the cinema comes back.
    func testADeletionDoesNotEraseAnEditItNeverSaw() throws {
        let a = station("Station A"), b = station("Station B")
        let prisma = KeySite(name: "Prisma", devices: [try device("Salle 1", in: a)])
        try a.upsert(prisma)
        try sync(a)
        try sync(b)

        clock += 5
        let salle2 = try device("Salle 2", in: b)
        try edit(b, prisma.id) { $0.devices.append(salle2) }
        clock += 5
        try a.removeSite(id: prisma.id)
        try sync(a)
        try sync(b)
        try sync(a)

        for store in [a, b] {
            XCTAssertEqual(screens(store, prisma.id), ["Salle 1", "Salle 2"], store.station)
            XCTAssertFalse(fm.fileExists(atPath: store.root.appendingPathComponent("Tombstones/\(prisma.id.uuidString).json").path),
                           store.station)
            let site = try XCTUnwrap(store.library.site(id: prisma.id))
            XCTAssertTrue(fm.fileExists(atPath: store.certificateURL(for: site.devices[1]).path), store.station)
        }
    }

    /// The same deletion, made after B's projector had reached A, stands.
    func testADeletionMadeAfterSeeingTheEditStillDeletes() throws {
        let a = station("Station A"), b = station("Station B")
        let prisma = KeySite(name: "Prisma", devices: [try device("Salle 1", in: a)])
        try a.upsert(prisma)
        try sync(a)
        try sync(b)

        clock += 5
        let salle2 = try device("Salle 2", in: b)
        try edit(b, prisma.id) { $0.devices.append(salle2) }
        try sync(b)
        try sync(a)
        clock += 5
        try a.removeSite(id: prisma.id)
        try sync(a)
        try sync(b)

        XCTAssertNil(a.library.site(id: prisma.id))
        XCTAssertNil(b.library.site(id: prisma.id))
    }

    // MARK: Three stations

    /// Laptop C adds a projector offline at 09:00. The office edits at 10:00
    /// (A) and, having pulled that, at 11:00 (B). C's version is older than
    /// the one B built on, yet nobody at the office ever saw it: its
    /// projector must survive.
    func testAThirdStationsOfflineEditOlderThanTheWinnersBaseIsNotDropped() throws {
        let a = station("Station A"), b = station("Station B"), c = station("Laptop C")
        let prisma = KeySite(name: "Prisma", devices: [try device("Salle 1", in: a)])
        try a.upsert(prisma)
        for store in [a, b, c] { try sync(store) }

        clock += 3_600
        let salle2 = try device("Salle 2", in: c)
        try edit(c, prisma.id) { $0.devices.append(salle2) }
        clock += 3_600
        try edit(a, prisma.id) { $0.email = "booth@prisma.example" }
        try sync(a)
        clock += 3_600
        try sync(b)
        try edit(b, prisma.id) { $0.notes = "Closed on Mondays" }
        try sync(b)

        clock += 3_600
        let report = try sync(c)
        XCTAssertEqual(report.conflictsKept, 1, "C's version is kept aside as well as merged")
        try sync(a)
        try sync(b)

        for store in [a, b, c] {
            let site = try XCTUnwrap(store.library.site(id: prisma.id), store.station)
            XCTAssertEqual(site.devices.map(\.name).sorted(), ["Salle 1", "Salle 2"], store.station)
            XCTAssertEqual(site.email, "booth@prisma.example", store.station)
            XCTAssertEqual(site.notes, "Closed on Mondays", store.station)
        }
    }

    // MARK: Two Macs with one name

    func testEveryLibraryGetsAStationOfItsOwnThatLasts() throws {
        let rootA = work.appendingPathComponent("A", isDirectory: true)
        let rootB = work.appendingPathComponent("B", isDirectory: true)
        let a = KeyLibraryStation.identifier(for: rootA, name: "Mac Studio", machine: "machine-1")
        let b = KeyLibraryStation.identifier(for: rootB, name: "Mac Studio", machine: "machine-2")

        XCTAssertNotEqual(a, b)
        XCTAssertTrue(a.hasPrefix("Mac Studio-"), a)
        XCTAssertEqual(KeyLibraryStation.identifier(for: rootA, name: "Renamed", machine: "machine-1"), a,
                       "the same on every launch, whatever the Mac is called since")
        // Carried to another Mac whole — Migration Assistant, a disk image —
        // it is a new station there.
        XCTAssertNotEqual(KeyLibraryStation.identifier(for: rootA, name: "Mac Studio", machine: "machine-3"), a)
        // A store opened without a station uses it.
        let store = KeyLibraryStore(root: rootB)
        XCTAssertEqual(store.station, KeyLibraryStation.identifier(for: rootB))
    }

    /// Two stations called "Mac Studio" edit one cinema at once. Each must
    /// still see the other's version as another station's.
    func testTwoStationsWithTheSameNameStillMergeEachOthersScreens() throws {
        let one = station("One", identifier: KeyLibraryStation.identifier(
            for: work.appendingPathComponent("One"), name: "Mac Studio", machine: "m1"))
        let two = station("Two", identifier: KeyLibraryStation.identifier(
            for: work.appendingPathComponent("Two"), name: "Mac Studio", machine: "m2"))
        let prisma = KeySite(name: "Prisma", devices: [try device("Salle 1", in: one)])
        try one.upsert(prisma)
        try sync(one)
        try sync(two)

        clock += 5
        let salle2 = try device("Salle 2", in: one)
        try edit(one, prisma.id) { $0.devices.append(salle2) }
        clock += 5
        try edit(two, prisma.id) { $0.notes = "Projectionist: Marie" }
        try sync(one)
        try sync(two)
        try sync(one)

        for store in [one, two] {
            XCTAssertEqual(screens(store, prisma.id), ["Salle 1", "Salle 2"])
            XCTAssertEqual(store.library.site(id: prisma.id)?.notes, "Projectionist: Marie")
        }

        // Their backups in one folder are told apart, too.
        let backups = work.appendingPathComponent("Backups", isDirectory: true)
        try KeyLibraryBackup.makeBackup(of: one.root, into: backups, station: one.station, date: clock)
        try KeyLibraryBackup.makeBackup(of: two.root, into: backups, station: two.station, date: clock)
        XCTAssertEqual(KeyLibraryBackup.prune(folder: backups, keep: 1, station: one.station), [])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: backups.path).count, 2)
    }

    // MARK: A merge racing a local edit

    /// A's pass merges B's new screen into the site and is still writing when
    /// A's operator types into the same site. The edit is later than the
    /// merge and stamped by the same station, but was not made after seeing
    /// it: B's screen must survive the next pass.
    func testAnEditTypedWhileAPassMergedTheSiteKeepsTheMergedScreens() throws {
        let a = station("Station A"), b = station("Station B")
        let prisma = KeySite(name: "Prisma", devices: [try device("Salle 1", in: a)])
        try a.upsert(prisma)
        try sync(a)
        try sync(b)

        clock += 5
        let salle2 = try device("Salle 2", in: b)
        try edit(b, prisma.id) { $0.devices.append(salle2) }
        try sync(b)
        clock += 5
        try edit(a, prisma.id) { $0.notes = "First" }

        // A's pass reads both sides and plans the merge...
        let plan = KeyLibrarySync.Plan.reconciling(KeyLibrarySync.Side.read(a.root),
                                                   KeyLibrarySync.Side.read(shared), station: a.station)
        XCTAssertEqual(plan.keep.count, 1)
        // ...the operator types before it writes locally...
        clock += 60
        try edit(a, prisma.id) { $0.notes = "Second" }
        XCTAssertEqual(screens(a, prisma.id), ["Salle 1"])
        // ...so the pass backs off here, and pushes the merge.
        _ = KeyLibrarySync.copy(plan.filesToPull, from: shared, to: a.root)
        XCTAssertEqual(KeyLibraryFiles.withLock(a.root) { KeyLibrarySync.apply(plan.local, to: a.root) }, 0)
        XCTAssertEqual(KeyLibrarySync.apply(plan.shared, to: shared), 1)

        try sync(a)
        try sync(b)
        for store in [a, b] {
            XCTAssertEqual(screens(store, prisma.id), ["Salle 1", "Salle 2"], store.station)
            XCTAssertEqual(store.library.site(id: prisma.id)?.notes, "Second", store.station)
        }
    }

    // MARK: A move racing an edit

    /// Station 1 moves a projector to another site while station 2 types
    /// into the site it came from. Whichever wins, the projector ends up in
    /// one site, not both.
    func testAProjectorMovedWhileItsSiteWasEditedEndsUpInOneSite() throws {
        for moveIsLater in [false, true] {
            try? fm.removeItem(at: work)
            try fm.createDirectory(at: shared, withIntermediateDirectories: true)
            let one = station("Station 1"), two = station("Station 2")
            let d1 = try device("Salle 1", in: one), d2 = try device("Salle 2", in: one)
            let source = KeySite(name: "Prisma", devices: [d1, d2])
            let destination = KeySite(name: "Prisma Annexe")
            try one.upsert(source)
            try one.upsert(destination)
            try sync(one)
            try sync(two)

            clock += 5
            if moveIsLater {
                try edit(two, source.id) { $0.email = "booth@prisma.example" }
                clock += 5
                try one.moveDevices([d1.id], from: source.id, to: destination.id)
            } else {
                try one.moveDevices([d1.id], from: source.id, to: destination.id)
                clock += 5
                try edit(two, source.id) { $0.email = "booth@prisma.example" }
            }
            try sync(one)
            try sync(two)
            try sync(one)

            for store in [one, two] {
                let holders = store.library.sites.filter { $0.devices.contains { $0.certificate.thumbprint == d1.certificate.thumbprint } }
                XCTAssertEqual(holders.map(\.name), ["Prisma Annexe"], "\(store.station), move later: \(moveIsLater)")
                XCTAssertEqual(screens(store, source.id), ["Salle 2"], "\(store.station), move later: \(moveIsLater)")
            }
        }
    }

    /// Two stations import the same projector into two different sites at
    /// once. The library keeps it in one: the newer.
    func testOneCertificateImportedIntoTwoSitesAtOnceEndsUpInOne() throws {
        let one = station("Station 1"), two = station("Station 2")
        let prisma = KeySite(name: "Prisma"), folio = KeySite(name: "Folio")
        try one.upsert(prisma)
        try one.upsert(folio)
        try sync(one)
        try sync(two)

        clock += 5
        let projector = try device("Salle 1", in: one)
        try edit(one, prisma.id) { $0.devices = [projector] }
        clock += 5
        var same = try device("Salle 1", in: two)
        same.certificate = projector.certificate
        try edit(two, folio.id) { $0.devices = [same] }
        try sync(one)
        try sync(two)
        try sync(one)

        for store in [one, two] {
            XCTAssertEqual(store.library.sites.filter { !$0.devices.isEmpty }.map(\.name), ["Folio"], store.station)
        }
    }

    // MARK: A write cut short

    /// Moving screens writes two records. If the second write fails, the
    /// screens must be in both sites, never in neither, and the store must
    /// show what is on disk.
    func testAMoveCutShortLeavesTheScreensSomewhereAndTheStoreShowsTheDisk() throws {
        let store = station("Station A")
        let d1 = try device("Salle 1", in: store)
        // "Alpha" sorts first: written in library order, the source — which
        // loses the screen — would reach the disk before the destination.
        let source = KeySite(name: "Alpha", devices: [d1])
        let destination = KeySite(name: "Beta")
        try store.upsert(source)
        try store.upsert(destination)

        // The destination's file can no longer be written.
        let blocked = store.root.appendingPathComponent("Sites/\(destination.id.uuidString).json")
        try fm.removeItem(at: blocked)
        try fm.createDirectory(at: blocked, withIntermediateDirectories: true)

        XCTAssertThrowsError(try store.moveDevices([d1.id], from: source.id, to: destination.id))

        let onDisk = KeyLibraryStore(root: store.root, station: "Reader")
        XCTAssertEqual(onDisk.library.site(id: source.id)?.devices.map(\.id), [d1.id], "never in neither")
        XCTAssertEqual(store.library, onDisk.library, "the store shows what is on disk")
    }

    // MARK: Records that name files outside their folder

    /// A site in the shared folder whose device names "../../DCPSigner/
    /// leaf.key" is never taken in, and no removal ever follows such a name.
    func testARecordNamingAFileOutsideItsFolderIsRefused() throws {
        let a = station("Station A")
        try a.upsert(KeySite(name: "Prisma"))
        try sync(a)

        // What the station's signer key would be, relative to Certificates/.
        let signer = work.appendingPathComponent("DCPSigner", isDirectory: true)
        try fm.createDirectory(at: signer, withIntermediateDirectories: true)
        let key = signer.appendingPathComponent("leaf.key")
        try Data("-----BEGIN PRIVATE KEY-----\n".utf8).write(to: key)
        try fm.setAttributes([.modificationDate: clock - 365 * 86_400], ofItemAtPath: key.path)

        let hostileDevice = KeyDevice(name: "Salle 1", certificateFile: "../../DCPSigner/leaf.key",
                                      originalFilename: "cert.pem",
                                      certificate: CertificateInfo(commonName: "SM.x", thumbprint: "x"))
        let hostile = KeySite(name: "Trojan", devices: [hostileDevice], updatedAt: clock, updatedBy: "Elsewhere")
        try KeyLibraryFiles.makeEncoder().encode(hostile)
            .write(to: shared.appendingPathComponent("Sites/\(hostile.id.uuidString).json"))
        var dkdm = ReceivedDKDM(file: "../../DCPSigner/leaf.key", originalFilename: "dkdm.xml",
                                contentTitle: "Film", cplID: UUID(), notBefore: clock, notAfter: clock,
                                keyCount: 1, recipientSubject: "CN=x", contentHash: "x")
        dkdm.updatedAt = clock
        try KeyLibraryFiles.makeEncoder().encode(dkdm)
            .write(to: shared.appendingPathComponent("DKDMs/\(dkdm.id.uuidString).json"))

        try sync(a)

        XCTAssertNil(a.library.site(id: hostile.id))
        XCTAssertTrue(a.library.receivedDKDMs.isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: key.path))

        // Even a record already in memory never removes it.
        try a.upsert(hostile)
        try a.removeSite(id: hostile.id)
        XCTAssertTrue(fm.fileExists(atPath: key.path))
        XCTAssertFalse(KeyLibraryFiles.removeIfOld("../../DCPSigner/leaf.key", in: "Certificates",
                                                   root: a.root, now: clock))
        XCTAssertTrue(a.certificateURL(for: hostileDevice).standardizedFileURL.path
            .hasPrefix(a.root.appendingPathComponent("Certificates").standardizedFileURL.path))
        XCTAssertTrue(fm.fileExists(atPath: key.path))
    }

    func testOnlyPlainFileNamesOfTheRightKindAreSafe() {
        for name in ["0a1b2c.pem", "used.pem", "\(UUID().uuidString).pem"] {
            XCTAssertTrue(KeyLibraryFiles.isSafeContentFileName(name, in: "Certificates"), name)
        }
        XCTAssertTrue(KeyLibraryFiles.isSafeContentFileName("0123456789abcdef.xml", in: "DKDMs"))
        for name in ["../leaf.key", "a/b.pem", ".pem", ".hidden.pem", "..", ".", "", "x.key", "x.xml",
                     "a\\b.pem", "a\u{0}.pem"] {
            XCTAssertFalse(KeyLibraryFiles.isSafeContentFileName(name, in: "Certificates"), name)
        }
        XCTAssertFalse(KeyLibraryFiles.isSafeContentFileName("x.pem", in: "DKDMs"))
        XCTAssertFalse(KeyLibraryFiles.isSafeContentFileName("x.pem", in: "Sites"))
    }
}
