import XCTest
@testable import AlphaDCPApp
@testable import AlphaDCPKit

/// When the shared library is synced, what the store shows afterwards, and —
/// the part that matters most — that an edit made while a pass is running is
/// neither lost nor left behind. Everything in temporary folders and a
/// throwaway defaults domain; the real address book is never touched.
@MainActor
final class KeyLibrarySyncControllerTests: XCTestCase {

    private var work: URL!
    private var shared: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        work = fm.temporaryDirectory
            .appendingPathComponent("KeyLibrarySyncControllerTests-\(UUID().uuidString)", isDirectory: true)
        shared = work.appendingPathComponent("Shared", isDirectory: true)
        try fm.createDirectory(at: shared, withIntermediateDirectories: true)
        suiteName = "KeyLibrarySyncControllerTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? fm.removeItem(at: work)
    }

    private func store(_ name: String) -> KeyLibraryStore {
        KeyLibraryStore(root: work.appendingPathComponent(name, isDirectory: true), station: name)
    }

    private func controller(_ store: KeyLibraryStore, debounce: TimeInterval = 0.05,
                            reconcile: KeyLibrarySyncController.Reconcile? = nil) -> KeyLibrarySyncController {
        if let reconcile {
            return KeyLibrarySyncController(store: store, defaults: defaults, debounce: debounce, period: 60,
                                            reconcile: reconcile)
        }
        return KeyLibrarySyncController(store: store, defaults: defaults, debounce: debounce, period: 60)
    }

    private func sharedHas(_ id: UUID) -> Bool {
        fm.fileExists(atPath: shared.appendingPathComponent("Sites/\(id.uuidString).json").path)
    }

    // MARK: Choosing a folder

    func testSharingAFolderPushesTheLibraryAndRemembersTheFolder() async throws {
        let local = store("Station A")
        let prisma = KeySite(name: "Prisma")
        try local.upsert(prisma)
        let sync = controller(local)

        let report = try await sync.shareLibrary(in: shared)

        XCTAssertEqual(report.pushed, 1)
        XCTAssertTrue(sharedHas(prisma.id))
        XCTAssertTrue(sync.isEnabled)
        XCTAssertEqual(defaults.string(forKey: KeyLibrarySyncController.Keys.sharedFolderPath), shared.path)
        XCTAssertNotNil(defaults.data(forKey: KeyLibrarySyncController.Keys.sharedFolderBookmark))
        guard case .synced = sync.status else { return XCTFail("\(sync.status)") }

        // A later launch picks the same folder up.
        XCTAssertTrue(controller(local).isEnabled)
    }

    func testARefusedFolderIsNotRemembered() async throws {
        let sync = controller(store("Station A"))
        try Data("x".utf8).write(to: shared.appendingPathComponent("Invoice.pdf"))

        do {
            try await sync.shareLibrary(in: shared)
            XCTFail("a folder holding other things is refused")
        } catch {
            XCTAssertEqual(error as? KeyLibrarySync.SyncError, .notALibrary(path: shared.path))
        }
        XCTAssertFalse(sync.isEnabled)
        XCTAssertNil(defaults.string(forKey: KeyLibrarySyncController.Keys.sharedFolderPath))
        XCTAssertEqual(sync.status, .off)
    }

    func testStoppingLeavesBothCopiesAsTheyAre() async throws {
        let local = store("Station A")
        let prisma = KeySite(name: "Prisma")
        try local.upsert(prisma)
        let sync = controller(local)
        try await sync.shareLibrary(in: shared)

        sync.stopSharing()

        XCTAssertFalse(sync.isEnabled)
        XCTAssertEqual(sync.status, .off)
        XCTAssertTrue(sharedHas(prisma.id))
        XCTAssertNotNil(local.library.site(id: prisma.id))
    }

    // MARK: Triggers

    func testALocalEditIsPushedShortlyAfterwards() async throws {
        let local = store("Station A")
        let sync = controller(local)
        try await sync.shareLibrary(in: shared)
        sync.start()

        let prisma = KeySite(name: "Prisma")
        try local.upsert(prisma)

        let deadline = Date().addingTimeInterval(5)
        while !sharedHas(prisma.id), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        await sync.waitUntilIdle()
        XCTAssertTrue(sharedHas(prisma.id), "pushed after the debounce, without being asked")
    }

    func testAPassThatPullsReloadsTheStore() async throws {
        let local = store("Station A"), other = store("Station B")
        let sync = controller(local)
        try await sync.shareLibrary(in: shared)
        let folio = KeySite(name: "Folio")
        try other.upsert(folio)
        try KeyLibrarySync.reconcile(local: other.root, shared: shared, station: other.station)

        await sync.syncNow()

        XCTAssertNotNil(local.library.site(id: folio.id))
        guard case .synced(_, let report) = sync.status else { return XCTFail("\(sync.status)") }
        XCTAssertEqual(report.pulled, 1)
    }

    func testAnUnreachableFolderIsReportedAndTheStationKeepsWorking() async throws {
        let local = store("Station A")
        let sync = controller(local)
        try await sync.shareLibrary(in: shared)
        let aside = work.appendingPathComponent("Aside", isDirectory: true)
        try fm.copyItem(at: shared, to: aside)
        try fm.removeItem(at: shared)

        let prisma = KeySite(name: "Prisma")
        try local.upsert(prisma)
        await sync.syncNow()

        XCTAssertEqual(sync.status, .unreachable(shared.path))
        XCTAssertNotNil(local.library.site(id: prisma.id))

        try fm.moveItem(at: aside, to: shared)
        await sync.syncNow()
        XCTAssertTrue(sharedHas(prisma.id), "caught up once the folder is back")
    }

    // MARK: Racing a local edit

    /// A pass pulls another station's cinema; while it is still finishing,
    /// the user saves an edit. Afterwards the store shows both, and the edit
    /// has reached the shared folder by a second pass — not by waiting for
    /// the next timer.
    func testAnEditMadeDuringAPassIsNeitherLostNorLeftBehind() async throws {
        let local = store("Station A"), other = store("Station B")
        let prisma = KeySite(name: "Prisma")
        try local.upsert(prisma)
        let sync0 = controller(local)
        try await sync0.shareLibrary(in: shared)

        let folio = KeySite(name: "Folio")
        try other.upsert(folio)
        try KeyLibrarySync.reconcile(local: other.root, shared: shared, station: other.station)

        let gate = PassGate()
        let sync = controller(local, debounce: 60) { localRoot, sharedRoot, station in
            let report = try KeyLibrarySync.reconcile(local: localRoot, shared: sharedRoot, station: station)
            gate.holdFirstPass()
            return report
        }
        sync.requestSync()
        await gate.waitUntilFirstPassIsHeld()

        // The first pass has read and written both sides; Folio is on
        // local disk but not yet in the store. Now the user edits.
        var edited = try XCTUnwrap(local.library.site(id: prisma.id))
        edited.city = "Bruxelles"
        try local.upsert(edited)
        gate.release()
        await sync.waitUntilIdle()

        XCTAssertEqual(gate.passes, 2, "the edit moved the revision, so a second pass followed")
        XCTAssertEqual(local.library.site(id: prisma.id)?.city, "Bruxelles", "the reload kept the edit")
        XCTAssertNotNil(local.library.site(id: folio.id), "and showed what was pulled")
        let pushed = try KeyLibraryFiles.makeDecoder().decode(
            KeySite.self, from: Data(contentsOf: shared.appendingPathComponent("Sites/\(prisma.id.uuidString).json")))
        XCTAssertEqual(pushed.city, "Bruxelles")
    }

    /// The same as above, but the edit is to the very site the pass pulled
    /// a new screen into — the store not having caught up yet. The screen
    /// survives the edit, here and in the shared folder.
    func testAnEditOfTheSiteAPassIsPullingKeepsWhatWasPulled() async throws {
        let local = store("Station A"), other = store("Station B")
        let prisma = KeySite(name: "Prisma")
        try local.upsert(prisma)
        let sync0 = controller(local)
        try await sync0.shareLibrary(in: shared)
        try KeyLibrarySync.reconcile(local: other.root, shared: shared, station: other.station)
        other.reload()
        try other.updateSite(id: prisma.id) { $0.city = "Bruxelles" }
        try KeyLibrarySync.reconcile(local: other.root, shared: shared, station: other.station)

        let gate = PassGate()
        let sync = controller(local, debounce: 60) { localRoot, sharedRoot, station in
            let report = try KeyLibrarySync.reconcile(local: localRoot, shared: sharedRoot, station: station)
            gate.holdFirstPass()
            return report
        }
        sync.requestSync()
        await gate.waitUntilFirstPassIsHeld()
        XCTAssertEqual(local.library.site(id: prisma.id)?.city, "", "pulled to disk, not yet in the store")

        try local.updateSite(id: prisma.id) { $0.notes = "Closed on Mondays" }
        gate.release()
        await sync.waitUntilIdle()

        XCTAssertEqual(local.library.site(id: prisma.id)?.city, "Bruxelles")
        XCTAssertEqual(local.library.site(id: prisma.id)?.notes, "Closed on Mondays")
        let pushed = try KeyLibraryFiles.makeDecoder().decode(
            KeySite.self, from: Data(contentsOf: shared.appendingPathComponent("Sites/\(prisma.id.uuidString).json")))
        XCTAssertEqual(pushed.city, "Bruxelles")
        XCTAssertEqual(pushed.notes, "Closed on Mondays")
    }

    /// Stop Sharing pressed while a pass that already pulled is running:
    /// what it pulled is on local disk, and the store shows it.
    func testStoppingDuringAPassStillShowsWhatItPulled() async throws {
        let local = store("Station A"), other = store("Station B")
        let sync0 = controller(local)
        try await sync0.shareLibrary(in: shared)
        let folio = KeySite(name: "Folio")
        try other.upsert(folio)
        try KeyLibrarySync.reconcile(local: other.root, shared: shared, station: other.station)

        let gate = PassGate()
        let sync = controller(local, debounce: 60) { localRoot, sharedRoot, station in
            let report = try KeyLibrarySync.reconcile(local: localRoot, shared: sharedRoot, station: station)
            gate.holdFirstPass()
            return report
        }
        sync.requestSync()
        await gate.waitUntilFirstPassIsHeld()
        sync.stopSharing()
        gate.release()
        await sync.waitUntilIdle()

        XCTAssertNotNil(local.library.site(id: folio.id))
        XCTAssertEqual(sync.status, .off)
    }

    /// A pass that wrote pulled records locally and then failed on the
    /// shared side has still changed local disk.
    func testAPassThatFailsAfterPullingStillShowsWhatItPulled() async throws {
        let local = store("Station A"), other = store("Station B")
        let sync0 = controller(local)
        try await sync0.shareLibrary(in: shared)
        let folio = KeySite(name: "Folio")
        try other.upsert(folio)
        try KeyLibrarySync.reconcile(local: other.root, shared: shared, station: other.station)

        struct SharedSideFailed: Error {}
        let sync = controller(local) { localRoot, sharedRoot, station in
            _ = try KeyLibrarySync.reconcile(local: localRoot, shared: sharedRoot, station: station)
            throw SharedSideFailed()
        }
        await sync.syncNow()

        guard case .failed = sync.status else { return XCTFail("\(sync.status)") }
        XCTAssertNotNil(local.library.site(id: folio.id))
    }

    /// The share dropped and left an empty mount point behind: the pass
    /// reports the folder unreachable and writes nothing into it.
    func testAnEmptyFolderInPlaceOfTheJoinedOneIsUnreachable() async throws {
        let local = store("Station A")
        try local.upsert(KeySite(name: "Prisma"))
        let sync = controller(local)
        try await sync.shareLibrary(in: shared)
        try fm.removeItem(at: shared)
        try fm.createDirectory(at: shared, withIntermediateDirectories: true)

        await sync.syncNow()

        XCTAssertEqual(sync.status, .unreachable(shared.path))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: shared.path), [])
    }

    func testRequestsDuringAPassFoldIntoOneMore() async throws {
        let local = store("Station A")
        let sync0 = controller(local)
        try await sync0.shareLibrary(in: shared)
        let gate = PassGate()
        let sync = controller(local, debounce: 60) { localRoot, sharedRoot, station in
            let report = try KeyLibrarySync.reconcile(local: localRoot, shared: sharedRoot, station: station)
            gate.holdFirstPass()
            return report
        }
        sync.requestSync()
        await gate.waitUntilFirstPassIsHeld()
        for _ in 0..<5 { sync.requestSync() }
        gate.release()
        await sync.waitUntilIdle()
        XCTAssertEqual(gate.passes, 2)
    }

    // MARK: Backups

    func testABackupIsMadeAtMostOncePerPeriodAndOldOnesPruned() async throws {
        let local = store("Station A")
        try local.upsert(KeySite(name: "Prisma"))
        let sync = controller(local)
        let folder = work.appendingPathComponent("Backups", isDirectory: true)
        sync.backupFolder = folder
        sync.backupFrequency = .daily
        sync.backupKeep = 1
        let start = Date(timeIntervalSince1970: 1_800_000_000)

        await sync.backUpIfDue(now: start)
        await sync.backUpIfDue(now: start.addingTimeInterval(3_600))
        XCTAssertEqual(KeyLibraryBackup.backups(in: folder, station: local.station).count, 1)
        XCTAssertEqual(sync.lastBackup, start)

        await sync.backUpIfDue(now: start.addingTimeInterval(25 * 3_600))
        let kept = KeyLibraryBackup.backups(in: folder, station: local.station)
        XCTAssertEqual(kept.count, 1, "keep 1")
        XCTAssertEqual(kept.first?.lastPathComponent,
                       KeyLibraryBackup.fileName(station: local.station, date: start.addingTimeInterval(25 * 3_600)))

        sync.backupFrequency = .off
        await sync.backUpIfDue(now: start.addingTimeInterval(100 * 86_400))
        XCTAssertEqual(sync.lastBackup, start.addingTimeInterval(25 * 3_600), "off means off")
    }

    /// Launch, a restored window and app activation all ask at once: one
    /// backup, which all of them wait for.
    func testBackupsAskedForTogetherMakeOne() async throws {
        let local = store("Station A")
        try local.upsert(KeySite(name: "Prisma"))
        let sync = controller(local)
        sync.backupFolder = work.appendingPathComponent("Backups", isDirectory: true)
        sync.backupFrequency = .daily
        let start = Date(timeIntervalSince1970: 1_800_000_000)

        async let first: Void = sync.backUpIfDue(now: start)
        async let second: Void = sync.backUpIfDue(now: start)
        async let third = sync.backUpNow(at: start)
        _ = await (first, second)
        let url = try await third

        XCTAssertEqual(sync.backupsStarted, 1)
        XCTAssertEqual(KeyLibraryBackup.backups(in: sync.backupFolder!, station: local.station), [url])
    }

    func testARestoreShowsInTheStoreAtOnce() async throws {
        let local = store("Station A")
        let prisma = KeySite(name: "Prisma")
        try local.upsert(prisma)
        let sync = controller(local)
        sync.backupFolder = work.appendingPathComponent("Backups", isDirectory: true)
        let zip = try await sync.backUpNow()
        try local.removeSite(id: prisma.id)

        try await sync.restore(from: zip)

        XCTAssertNotNil(local.library.site(id: prisma.id))
    }
}

/// Holds the first pass after its work is done, until the test releases it,
/// and counts passes.
private final class PassGate: @unchecked Sendable {
    private let lock = NSLock()
    private let released = DispatchSemaphore(value: 0)
    private var count = 0
    private var isHeld = false

    var passes: Int { lock.withLock { count } }

    func holdFirstPass() {
        let first = lock.withLock { () -> Bool in
            count += 1
            return count == 1
        }
        guard first else { return }
        lock.withLock { isHeld = true }
        released.wait()
    }

    /// Polls rather than blocks: the pass is started by a task on the main
    /// actor, which a blocked main thread would never let run.
    func waitUntilFirstPassIsHeld() async {
        let deadline = Date().addingTimeInterval(10)
        while !lock.withLock({ isHeld }), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(lock.withLock { isHeld }, "the first pass never got going")
    }

    func release() { released.signal() }
}
