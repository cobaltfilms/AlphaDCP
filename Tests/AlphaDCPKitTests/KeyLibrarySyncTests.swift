import XCTest
@testable import AlphaDCPKit

/// Two stations and a shared folder: what one station does reaches the
/// other, whichever way round, through deletions, offline spells and the two
/// of them editing at once.
@MainActor
final class KeyLibrarySyncTests: XCTestCase {

    private var work: URL!
    private var shared: URL!
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private let fm = FileManager.default

    override func setUpWithError() throws {
        work = fm.temporaryDirectory
            .appendingPathComponent("KeyLibrarySyncTests-\(UUID().uuidString)", isDirectory: true)
        shared = work.appendingPathComponent("Shared", isDirectory: true)
        try fm.createDirectory(at: shared, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: work)
    }

    private func station(_ name: String) -> KeyLibraryStore {
        let store = KeyLibraryStore(root: work.appendingPathComponent(name, isDirectory: true), station: name)
        store.now = { [unowned self] in self.clock }
        return store
    }

    @discardableResult
    private func sync(_ store: KeyLibraryStore) throws -> KeyLibrarySync.SyncReport {
        let report = try KeyLibrarySync.reconcile(local: store.root, shared: shared, station: store.station, now: clock)
        if report.localChanged { store.reload() }
        return report
    }

    /// A device with its certificate file in place, as an import leaves it.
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
        var site = try XCTUnwrap(store.library.site(id: id))
        change(&site)
        try store.upsert(site)
    }

    // MARK: Joining

    func testAnEmptySharedFolderReceivesEverything() throws {
        let a = station("Station A")
        let prisma = KeySite(name: "Prisma", devices: [try device("Salle 1", in: a)])
        try a.upsert(prisma)
        try a.createFolder(name: "Belgium", kind: .cinema)

        let report = try sync(a)

        XCTAssertEqual(report.pushed, 2)
        XCTAssertEqual(report.pulled, 0)
        XCTAssertEqual(report.filesPushed, 1)
        XCTAssertFalse(report.localChanged)
        XCTAssertEqual(KeyLibraryFiles.declaredFormatVersion(shared), 2)
        XCTAssertTrue(fm.fileExists(atPath: shared.appendingPathComponent("Sites/\(prisma.id.uuidString).json").path))
        XCTAssertTrue(fm.fileExists(atPath: shared.appendingPathComponent("Certificates/\(prisma.devices[0].certificateFile)").path))
    }

    func testAStationJoiningPullsTheLibraryAndItsCertificates() throws {
        let a = station("Station A"), b = station("Station B")
        let prisma = KeySite(name: "Prisma", devices: [try device("Salle 1", in: a)])
        try a.upsert(prisma)
        try sync(a)

        let report = try sync(b)

        XCTAssertEqual(report.pulled, 1)
        XCTAssertEqual(report.filesPulled, 1)
        XCTAssertTrue(report.localChanged)
        XCTAssertEqual(b.library.sites.map(\.name), ["Prisma"])
        XCTAssertTrue(fm.fileExists(atPath: b.certificateURL(for: b.library.sites[0].devices[0]).path))
    }

    func testJoiningWithALibraryOfItsOwnMergesTheTwo() throws {
        let a = station("Station A"), b = station("Station B")
        try a.upsert(KeySite(name: "Prisma"))
        try b.upsert(KeySite(name: "Folio"))
        try b.upsert(KeySite(kind: .facility, name: "Lab"))

        try sync(a)
        try sync(b)
        try sync(a)

        XCTAssertEqual(Set(a.library.sites.map(\.name)), ["Prisma", "Folio", "Lab"])
        XCTAssertEqual(Set(b.library.sites.map(\.name)), ["Prisma", "Folio", "Lab"])
    }

    func testANestedFolderIsRefused() throws {
        let a = station("Station A")
        try a.upsert(KeySite(name: "Prisma"))
        let inside = a.root.appendingPathComponent("Shared", isDirectory: true)
        try fm.createDirectory(at: inside, withIntermediateDirectories: true)

        XCTAssertThrowsError(try KeyLibrarySync.reconcile(local: a.root, shared: inside, station: "A")) {
            XCTAssertEqual($0 as? KeyLibrarySync.SyncError, .nested)
        }
        XCTAssertThrowsError(try KeyLibrarySync.reconcile(local: a.root, shared: work, station: "A")) {
            XCTAssertEqual($0 as? KeyLibrarySync.SyncError, .nested)
        }
        XCTAssertThrowsError(try KeyLibrarySync.reconcile(local: a.root, shared: a.root, station: "A"))
    }

    func testAFolderHoldingSomethingElseIsRefused() throws {
        let a = station("Station A")
        try a.upsert(KeySite(name: "Prisma"))
        try Data("x".utf8).write(to: shared.appendingPathComponent("Budget 2027.xlsx"))

        XCTAssertThrowsError(try sync(a)) {
            XCTAssertEqual($0 as? KeyLibrarySync.SyncError, .notALibrary(path: shared.path))
        }
        XCTAssertFalse(fm.fileExists(atPath: shared.appendingPathComponent("Sites").path), "nothing written")

        try fm.removeItem(at: shared.appendingPathComponent("Budget 2027.xlsx"))
        try Data().write(to: shared.appendingPathComponent(".DS_Store"))
        XCTAssertNoThrow(try sync(a), "Finder's own files do not count")
    }

    func testALibraryFromANewerVersionIsLeftAlone() throws {
        let a = station("Station A")
        try a.upsert(KeySite(name: "Prisma"))
        try Data(#"{"formatVersion": 3}"#.utf8).write(to: shared.appendingPathComponent("KeyLibrary.format"))
        XCTAssertThrowsError(try sync(a)) {
            XCTAssertEqual($0 as? KeyLibrarySync.SyncError, .newerFormat(3))
        }
    }

    // MARK: Changes, both ways

    func testEditsToDifferentRecordsOnTwoStationsBothSurvive() throws {
        let a = station("Station A"), b = station("Station B")
        let prisma = KeySite(name: "Prisma"), folio = KeySite(name: "Folio")
        try a.upsert(prisma)
        try a.upsert(folio)
        try sync(a)
        try sync(b)

        clock += 60
        try edit(a, prisma.id) { $0.city = "Bruxelles" }
        try edit(b, folio.id) { $0.city = "Riverside" }
        try sync(a)
        try sync(b)
        try sync(a)

        for store in [a, b] {
            XCTAssertEqual(store.library.site(id: prisma.id)?.city, "Bruxelles", store.station)
            XCTAssertEqual(store.library.site(id: folio.id)?.city, "Riverside", store.station)
        }
    }

    func testTheSameRecordEditedOnBothKeepsTheNewestWhicheverSyncsFirst() throws {
        for newerSyncsFirst in [true, false] {
            try? fm.removeItem(at: work)
            try fm.createDirectory(at: shared, withIntermediateDirectories: true)
            let a = station("Station A"), b = station("Station B")
            let prisma = KeySite(name: "Prisma")
            try a.upsert(prisma)
            try sync(a)
            try sync(b)

            clock += 60
            try edit(a, prisma.id) { $0.email = "older@prisma.example" }
            clock += 60
            try edit(b, prisma.id) { $0.email = "newer@prisma.example" }

            for store in newerSyncsFirst ? [b, a, b] : [a, b, a] { try sync(store) }

            XCTAssertEqual(a.library.site(id: prisma.id)?.email, "newer@prisma.example", "\(newerSyncsFirst)")
            XCTAssertEqual(b.library.site(id: prisma.id)?.email, "newer@prisma.example", "\(newerSyncsFirst)")
        }
    }

    func testADeletionReachesTheOtherStationAndStaysDeleted() throws {
        let a = station("Station A"), b = station("Station B")
        let prisma = KeySite(name: "Prisma")
        try a.upsert(prisma)
        try sync(a)
        try sync(b)

        clock += 60
        try a.removeSite(id: prisma.id)
        try sync(a)
        let report = try sync(b)

        XCTAssertEqual(report.pulled, 1)
        XCTAssertNil(b.library.site(id: prisma.id))
        XCTAssertFalse(fm.fileExists(atPath: shared.appendingPathComponent("Sites/\(prisma.id.uuidString).json").path))
        XCTAssertTrue(fm.fileExists(atPath: b.root.appendingPathComponent("Tombstones/\(prisma.id.uuidString).json").path))

        // B's older copy cannot bring it back on a later pass.
        try sync(b)
        try sync(a)
        XCTAssertNil(a.library.site(id: prisma.id))
    }

    func testAnEditMadeAfterADeletionBringsTheRecordBack() throws {
        let a = station("Station A"), b = station("Station B")
        let prisma = KeySite(name: "Prisma")
        try a.upsert(prisma)
        try sync(a)
        try sync(b)

        clock += 60
        try a.removeSite(id: prisma.id)
        clock += 60
        try edit(b, prisma.id) { $0.notes = "Still screening" }
        try sync(a)
        try sync(b)
        try sync(a)

        for store in [a, b] {
            XCTAssertEqual(store.library.site(id: prisma.id)?.notes, "Still screening", store.station)
            XCTAssertFalse(fm.fileExists(atPath: store.root.appendingPathComponent("Tombstones/\(prisma.id.uuidString).json").path))
        }
        XCTAssertFalse(fm.fileExists(atPath: shared.appendingPathComponent("Tombstones/\(prisma.id.uuidString).json").path))
    }

    // MARK: Offline

    func testAnUnreachableFolderIsReportedAndCaughtUpWithLater() throws {
        let a = station("Station A"), b = station("Station B")
        try a.upsert(KeySite(name: "Prisma"))
        try sync(a)
        try sync(b)

        // The share is unmounted: the folder is simply not there.
        let unmounted = work.appendingPathComponent("Unmounted")
        try fm.moveItem(at: shared, to: unmounted)
        clock += 60
        let folio = KeySite(name: "Folio")
        try a.upsert(folio)
        XCTAssertThrowsError(try sync(a)) {
            XCTAssertEqual($0 as? KeyLibrarySync.SyncError, .unreachable(path: shared.path))
        }
        XCTAssertFalse(fm.fileExists(atPath: shared.path), "an unmounted share's mount point is never created")
        XCTAssertNotNil(a.library.site(id: folio.id), "the station keeps working on its own copy")

        try fm.moveItem(at: unmounted, to: shared)
        try sync(a)
        try sync(b)
        XCTAssertEqual(Set(b.library.sites.map(\.name)), ["Prisma", "Folio"])
    }

    // MARK: Files

    func testContentFilesAreCopiedButNeverOverwritten() throws {
        let a = station("Station A"), b = station("Station B")
        let salle = try device("Salle 1", in: a)
        try a.upsert(KeySite(name: "Prisma", devices: [salle]))
        try sync(a)

        // B already has a file of that name. Content-addressed: it is the
        // same certificate, and the pass does not rewrite it.
        let mine = b.root.appendingPathComponent("Certificates/\(salle.certificateFile)")
        try fm.createDirectory(at: mine.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("B's copy".utf8).write(to: mine)

        let report = try sync(b)
        XCTAssertEqual(report.filesPulled, 0)
        XCTAssertEqual(try String(contentsOf: mine, encoding: .utf8), "B's copy")
    }

    func testAFileNoRecordNamesIsNotCarriedAcross() throws {
        let a = station("Station A"), b = station("Station B")
        try a.upsert(KeySite(name: "Prisma"))
        let stray = a.root.appendingPathComponent("Certificates/stray.pem")
        try fm.createDirectory(at: stray.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("stray".utf8).write(to: stray)

        try sync(a)
        try sync(b)

        XCTAssertFalse(fm.fileExists(atPath: shared.appendingPathComponent("Certificates/stray.pem").path))
    }

    // MARK: What sync clients leave in the shared folder

    func testAConflictCopyInTheSharedFolderIsResolvedAndPulled() throws {
        let a = station("Station A"), b = station("Station B")
        let prisma = KeySite(name: "Prisma")
        try a.upsert(prisma)
        try sync(a)

        var newer = try XCTUnwrap(a.library.site(id: prisma.id))
        newer.city = "Bruxelles"
        newer.updatedAt = clock + 60
        newer.updatedBy = "Station C"
        try KeyLibraryFiles.makeEncoder().encode(newer)
            .write(to: shared.appendingPathComponent("Sites/\(prisma.id.uuidString) (Station C's conflicted copy 2026-11-09).json"))

        let report = try sync(b)

        XCTAssertGreaterThanOrEqual(report.conflictsResolved, 1)
        XCTAssertEqual(b.library.site(id: prisma.id)?.city, "Bruxelles")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: shared.appendingPathComponent("Sites").path),
                       ["\(prisma.id.uuidString).json"])
        try sync(a)
        XCTAssertEqual(a.library.site(id: prisma.id)?.city, "Bruxelles")
    }

    /// In the shared folder an unreadable file is most likely a later
    /// version's record. Moving it out would delete it from the share for
    /// every station; it is counted and left where it is.
    func testAnUnreadableFileInTheSharedFolderIsLeftWhereItIs() throws {
        let a = station("Station A")
        try a.upsert(KeySite(name: "Prisma"))
        try sync(a)
        let broken = shared.appendingPathComponent("Sites/broken.json")
        try Data("<html>".utf8).write(to: broken)

        let report = try sync(a)
        try sync(a)

        XCTAssertEqual(report.unreadable, 1)
        XCTAssertTrue(fm.fileExists(atPath: broken.path))
        XCTAssertFalse(fm.fileExists(atPath: shared.appendingPathComponent("Unreadable").path))
        XCTAssertEqual(a.library.sites.map(\.name), ["Prisma"])
    }

    /// A later AlphaDCP wrote a version of a record this one cannot decode.
    /// This station holds an older, readable one: it is never pushed over
    /// the newer one.
    func testARecordFromALaterVersionIsNeverOverwritten() throws {
        let a = station("Station A")
        let prisma = KeySite(name: "Prisma")
        try a.upsert(prisma)
        try sync(a)
        let url = shared.appendingPathComponent("Sites/\(prisma.id.uuidString).json")
        let newer = Data(#"{"id":"\#(prisma.id.uuidString)","updatedAt":"2040-01-01T00:00:00Z","name":7}"#.utf8)
        try newer.write(to: url)

        clock += 60
        try edit(a, prisma.id) { $0.city = "Older, but readable here" }
        try sync(a)

        XCTAssertEqual(try Data(contentsOf: url), newer)
    }

    func testAnUnreadableFileInTheLocalLibraryIsSetAside() throws {
        let a = station("Station A")
        try a.upsert(KeySite(name: "Prisma"))
        try Data("<html>".utf8).write(to: a.root.appendingPathComponent("Sites/broken.json"))
        let report = try sync(a)
        XCTAssertEqual(report.unreadable, 1)
        XCTAssertTrue(fm.fileExists(atPath: a.root.appendingPathComponent("Unreadable/Sites-broken.json").path))
    }

    func testOldTombstonesArePrunedOnBothSides() throws {
        let a = station("Station A"), b = station("Station B")
        let prisma = KeySite(name: "Prisma")
        try a.upsert(prisma)
        try sync(a)
        try sync(b)
        try a.removeSite(id: prisma.id)
        try sync(a)
        try sync(b)

        clock += 181 * 86_400
        try sync(a)
        let name = "Tombstones/\(prisma.id.uuidString).json"
        XCTAssertFalse(fm.fileExists(atPath: shared.appendingPathComponent(name).path))
        XCTAssertFalse(fm.fileExists(atPath: a.root.appendingPathComponent(name).path))
    }

    // MARK: Racing a local edit

    /// The pass decides on what it read; an edit made at this station after
    /// that, before the pass writes, must not be replaced by the older
    /// version the pass is carrying.
    func testAPassNeverOverwritesAnEditMadeWhileItRan() throws {
        let a = station("Station A"), b = station("Station B")
        let prisma = KeySite(name: "Prisma")
        try a.upsert(prisma)
        try sync(a)
        try sync(b)
        clock += 60
        try edit(b, prisma.id) { $0.city = "From B" }
        try sync(b)

        // A's pass reads both sides and plans to pull B's version...
        let plan = KeyLibrarySync.Plan.reconciling(KeyLibrarySync.Side.read(a.root),
                                                   KeyLibrarySync.Side.read(shared))
        XCTAssertEqual(plan.local.count, 1)
        // ...and A's user saves an edit of their own before it writes.
        clock += 60
        try edit(a, prisma.id) { $0.city = "From A, later" }

        let written = KeyLibraryFiles.withLock(a.root) { KeyLibrarySync.apply(plan.local, to: a.root) }

        XCTAssertEqual(written, 0)
        a.reload()
        XCTAssertEqual(a.library.site(id: prisma.id)?.city, "From A, later")
        try sync(a)
        try sync(b)
        XCTAssertEqual(b.library.site(id: prisma.id)?.city, "From A, later")
    }

    func testAPassNeverDeletesARecordEditedAfterItsTombstone() throws {
        let a = station("Station A"), b = station("Station B")
        let prisma = KeySite(name: "Prisma")
        try a.upsert(prisma)
        try sync(a)
        try sync(b)
        clock += 60
        try b.removeSite(id: prisma.id)
        try sync(b)

        let plan = KeyLibrarySync.Plan.reconciling(KeyLibrarySync.Side.read(a.root),
                                                   KeyLibrarySync.Side.read(shared))
        clock += 60
        try edit(a, prisma.id) { $0.notes = "Reopened" }
        _ = KeyLibraryFiles.withLock(a.root) { KeyLibrarySync.apply(plan.local, to: a.root) }

        a.reload()
        XCTAssertEqual(a.library.site(id: prisma.id)?.notes, "Reopened")
    }

    // MARK: An edit on a library the store has not caught up with

    /// The pass has written B's new screen to A's disk, and is still busy
    /// with the shared folder; A's store still shows the old site. A's
    /// operator types in the notes of THAT site. The edit is made on what
    /// the pass wrote, not over it.
    func testAnEditOfTheRecordAPassJustPulledKeepsWhatItPulled() throws {
        let a = station("Station A"), b = station("Station B")
        let prisma = KeySite(name: "Prisma", devices: [try device("Salle 1", in: a)])
        try a.upsert(prisma)
        try sync(a)
        try sync(b)

        clock += 60
        let salle2 = try device("Salle 2", in: b)
        try edit(b, prisma.id) { $0.devices.append(salle2) }
        try sync(b)

        clock += 1
        // The pass, without the reload that follows it.
        try KeyLibrarySync.reconcile(local: a.root, shared: shared, station: a.station, now: clock)
        XCTAssertTrue(a.isBehindDisk)
        XCTAssertEqual(a.library.site(id: prisma.id)?.devices.count, 1, "the store has not caught up")

        clock += 1
        try a.updateSite(id: prisma.id) { $0.notes = "Projectionist: Marie" }

        XCTAssertEqual(a.library.site(id: prisma.id)?.devices.map(\.name), ["Salle 1", "Salle 2"])
        XCTAssertEqual(a.library.site(id: prisma.id)?.notes, "Projectionist: Marie")
        try sync(a)
        try sync(b)
        XCTAssertEqual(b.library.site(id: prisma.id)?.devices.map(\.name), ["Salle 1", "Salle 2"])
        XCTAssertEqual(b.library.site(id: prisma.id)?.notes, "Projectionist: Marie")
    }

    /// Catching up reads only what the pass wrote, and comes out the same as
    /// reading everything.
    func testCatchingUpAfterAPassGivesWhatAFullLoadGives() throws {
        let a = station("Station A"), b = station("Station B")
        let prisma = KeySite(name: "Prisma"), folio = KeySite(name: "Folio"), saturne = KeySite(name: "Saturne")
        for site in [prisma, folio, saturne] { try a.upsert(site) }
        try sync(a)
        try sync(b)

        clock += 60
        try edit(b, prisma.id) { $0.city = "Bruxelles" }
        try b.removeSite(id: folio.id)
        try b.upsert(KeySite(name: "Vérité"))
        try sync(b)
        try KeyLibrarySync.reconcile(local: a.root, shared: shared, station: a.station, now: clock)

        a.catchUp()

        XCTAssertFalse(a.isBehindDisk)
        let full = KeyLibraryStore(root: a.root, station: "Elsewhere")
        XCTAssertEqual(a.library, full.library)
        XCTAssertEqual(Set(a.library.sites.map(\.name)), ["Prisma", "Saturne", "Vérité"])
    }

    // MARK: Clocks that disagree

    /// Station A's clock is ten minutes fast. B, having seen A's version,
    /// corrects it five minutes later in real time — its clock says earlier
    /// than A's stamp. The correction still wins.
    func testAnEditMadeAfterSeeingAVersionBeatsItWhateverTheClocks() throws {
        let a = station("Station A"), b = station("Station B")
        a.now = { [unowned self] in self.clock + 600 }
        let prisma = KeySite(name: "Prisma")
        try a.upsert(prisma)
        try sync(a)
        try sync(b)

        clock += 60
        try edit(a, prisma.id) { $0.email = "wrong@prisma.example" }
        try sync(a)
        try sync(b)
        clock += 300
        try edit(b, prisma.id) { $0.email = "right@prisma.example" }
        try sync(b)
        try sync(a)

        XCTAssertEqual(a.library.site(id: prisma.id)?.email, "right@prisma.example")
        XCTAssertEqual(b.library.site(id: prisma.id)?.email, "right@prisma.example")
    }

    func testADeletionMadeAfterSeeingAVersionBeatsItWhateverTheClocks() throws {
        let a = station("Station A"), b = station("Station B")
        a.now = { [unowned self] in self.clock + 600 }
        let prisma = KeySite(name: "Prisma")
        try a.upsert(prisma)
        try sync(a)
        try sync(b)

        clock += 60
        try b.removeSite(id: prisma.id)
        try sync(b)
        try sync(a)
        try sync(b)

        XCTAssertNil(a.library.site(id: prisma.id))
        XCTAssertNil(b.library.site(id: prisma.id), "not brought back by the record's fast stamp")
    }

    // MARK: The same site edited at two stations at once

    /// B imports a screen into a site while A types in its notes; neither has
    /// seen the other's version. A's is newer and stands — with B's screen,
    /// and B's version kept in Conflicts/.
    func testScreensAddedAtOneStationSurviveAnEditAtAnotherMadeAtTheSameTime() throws {
        let a = station("Station A"), b = station("Station B")
        let prisma = KeySite(name: "Prisma", devices: [try device("Salle 1", in: a)])
        try a.upsert(prisma)
        try sync(a)
        try sync(b)

        clock += 5
        let salle2 = try device("Salle 2", in: b)
        try edit(b, prisma.id) { $0.devices.append(salle2) }
        clock += 5
        try edit(a, prisma.id) { $0.notes = "Closed on Mondays" }
        let reportB = try sync(b)
        let reportA = try sync(a)
        try sync(b)

        XCTAssertEqual(reportB.conflictsKept, 0)
        XCTAssertEqual(reportA.conflictsKept, 1)
        for store in [a, b] {
            let site = try XCTUnwrap(store.library.site(id: prisma.id), store.station)
            XCTAssertEqual(site.devices.map(\.name), ["Salle 1", "Salle 2"], store.station)
            XCTAssertEqual(site.notes, "Closed on Mondays", store.station)
            XCTAssertTrue(fm.fileExists(atPath: store.certificateURL(for: site.devices[1]).path), store.station)
        }
        // Kept by the station whose pass settled it, which says so.
        XCTAssertEqual(KeyLibraryFiles.keptConflicts(in: shared), [])
        let kept = KeyLibraryFiles.keptConflicts(in: a.root)
        XCTAssertEqual(kept.count, 1)
        XCTAssertTrue(kept[0].lastPathComponent.contains("Station B"))
        XCTAssertEqual(try KeyLibraryFiles.makeDecoder().decode(KeySite.self, from: Data(contentsOf: kept[0]))
            .devices.count, 2, "B's version, as it was")

        // Settled: later passes keep nothing more.
        clock += 60
        XCTAssertEqual(try sync(a).conflictsKept, 0)
        XCTAssertEqual(try sync(b).conflictsKept, 0)
    }

    /// One station after the other, each having seen the previous version,
    /// is not a conflict, and nothing is kept.
    func testEditsInTurnKeepNothingAside() throws {
        let a = station("Station A"), b = station("Station B")
        let prisma = KeySite(name: "Prisma")
        try a.upsert(prisma)
        try sync(a)
        try sync(b)
        for round in 1...3 {
            clock += 30
            try edit(a, prisma.id) { $0.notes = "A \(round)" }
            try sync(a)
            try sync(b)
            clock += 30
            try edit(b, prisma.id) { $0.notes = "B \(round)" }
            try sync(b)
            try sync(a)
        }
        XCTAssertEqual(a.library.site(id: prisma.id)?.notes, "B 3")
        XCTAssertEqual(KeyLibraryFiles.keptConflicts(in: shared), [])
        XCTAssertEqual(KeyLibraryFiles.keptConflicts(in: a.root), [])
        XCTAssertEqual(KeyLibraryFiles.keptConflicts(in: b.root), [])
    }

    // MARK: A share that dropped

    /// macOS leaves an empty mount point behind when a share drops. Joined
    /// once, a folder without the library in it is unreachable — never a new
    /// library on the boot disk.
    func testAnEmptyFolderWhereTheJoinedLibraryWasIsUnreachable() throws {
        let a = station("Station A")
        try a.upsert(KeySite(name: "Prisma"))
        try sync(a)
        let volume = KeyLibrarySync.volumeIdentifier(of: shared)
        XCTAssertNoThrow(try KeyLibrarySync.checkStillJoined(shared, volume: volume))

        try fm.removeItem(at: shared)
        try fm.createDirectory(at: shared, withIntermediateDirectories: true)
        XCTAssertThrowsError(try KeyLibrarySync.checkStillJoined(shared, volume: volume)) {
            XCTAssertEqual($0 as? KeyLibrarySync.SyncError, .unreachable(path: shared.path))
        }
        XCTAssertThrowsError(try KeyLibrarySync.checkStillJoined(shared, volume: "another-volume"))
    }
}
