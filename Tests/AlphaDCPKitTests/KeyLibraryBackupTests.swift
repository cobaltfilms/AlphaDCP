import XCTest
@testable import AlphaDCPKit

/// Backups of the address book: what goes into the archive (and what never
/// does), which archives pruning keeps, and a restore that brings back what
/// was lost without undoing what was done since.
@MainActor
final class KeyLibraryBackupTests: XCTestCase {

    private var work: URL!
    private var backups: URL!
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private let fm = FileManager.default

    override func setUpWithError() throws {
        work = fm.temporaryDirectory
            .appendingPathComponent("KeyLibraryBackupTests-\(UUID().uuidString)", isDirectory: true)
        backups = work.appendingPathComponent("Backups", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: work)
    }

    private func makeStore() -> KeyLibraryStore {
        let store = KeyLibraryStore(root: work.appendingPathComponent("KeyManagement", isDirectory: true),
                                    station: "Booth Mac")
        store.now = { [unowned self] in self.clock }
        return store
    }

    @discardableResult
    private func openssl(_ args: [String]) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        p.arguments = args
        p.currentDirectoryURL = work
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }

    /// A cinema's CERTS folder as they are sometimes sent: the projector's
    /// certificate, its CA — and, by mistake, the private key beside them.
    private func certsFolderWithAKey() throws -> URL {
        let ext = work.appendingPathComponent("x.ext")
        try "[ ca ]\nbasicConstraints = critical,CA:TRUE\nkeyUsage = keyCertSign\n[ leaf ]\nbasicConstraints = critical,CA:FALSE\nkeyUsage = digitalSignature,keyEncipherment\n"
            .write(to: ext, atomically: true, encoding: .utf8)
        let dir = work.appendingPathComponent("CERTS/Salle 1", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        XCTAssertEqual(try openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "root.key",
                                    "-out", "root.pem", "-days", "3650", "-subj", "/O=Test/CN=.root"]), 0)
        XCTAssertEqual(try openssl(["x509", "-in", "root.pem", "-signkey", "root.key", "-out", "root.pem",
                                    "-days", "3650", "-extfile", ext.path, "-extensions", "ca"]), 0)
        XCTAssertEqual(try openssl(["req", "-new", "-newkey", "rsa:2048", "-nodes", "-keyout", "CERTS/Salle 1/leaf.key",
                                    "-out", "leaf.csr", "-subj", "/O=Test/CN=SM.Test.1/dnQualifier=abc="]), 0)
        XCTAssertEqual(try openssl(["x509", "-req", "-in", "leaf.csr", "-CA", "root.pem", "-CAkey", "root.key",
                                    "-CAcreateserial", "-out", "CERTS/Salle 1/leaf.pem", "-days", "365",
                                    "-extfile", ext.path, "-extensions", "leaf"]), 0)
        return work.appendingPathComponent("CERTS", isDirectory: true)
    }

    private func unzip(_ zip: URL) throws -> URL {
        let out = work.appendingPathComponent("Unzipped-\(UUID().uuidString)", isDirectory: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-x", "-k", zip.path, out.path]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        return out
    }

    private func allFiles(under root: URL) -> [URL] {
        let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])
        return (walker?.allObjects as? [URL] ?? []).filter {
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
    }

    // MARK: Making one

    func testABackupHoldsTheWholeLibraryAndNoPrivateKey() throws {
        let store = makeStore()
        let (site, report) = try store.importSite(fromFolder: try certsFolderWithAKey())
        XCTAssertEqual(report.added.count, 1, "\(report.skipped)")
        try store.createFolder(name: "Belgium", kind: .cinema)

        let zip = try KeyLibraryBackup.makeBackup(of: store.root, into: backups, station: "Booth Mac", date: clock)

        XCTAssertEqual(zip.deletingLastPathComponent().standardizedFileURL, backups.standardizedFileURL)
        XCTAssertNotNil(zip.lastPathComponent.range(
            of: #"^KeyManagement-Backup-Booth Mac-\d{4}-\d{2}-\d{2}-\d{4}\.zip$"#, options: .regularExpression),
            zip.lastPathComponent)
        let unzipped = try unzip(zip)
        let library = unzipped.appendingPathComponent("KeyManagement")
        let names = Set((fm.enumerator(atPath: library.path)?.allObjects as? [String] ?? []))
        XCTAssertTrue(names.contains("KeyLibrary.format"), "\(names)")
        XCTAssertTrue(names.contains("Sites/\(site.id.uuidString).json"), "\(names)")
        XCTAssertTrue(names.contains("Certificates/\(site.devices[0].certificateFile)"), "\(names)")
        XCTAssertEqual(names.filter { $0.hasPrefix("Folders/") }.count, 1)

        for file in allFiles(under: unzipped) {
            let text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
            XCTAssertFalse(text.contains("PRIVATE KEY"), file.lastPathComponent)
        }
    }

    func testTheFileNameSaysWhichStationAndWhen() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let date = calendar.date(from: DateComponents(year: 2026, month: 11, day: 9, hour: 14, minute: 5))!
        XCTAssertEqual(KeyLibraryBackup.fileName(station: "Booth Mac", date: date),
                       "KeyManagement-Backup-Booth Mac-2026-11-09-1405.zip")
        XCTAssertEqual(KeyLibraryBackup.fileName(station: "a/b:c", date: date),
                       "KeyManagement-Backup-a-b-c-2026-11-09-1405.zip")
    }

    func testThereIsNothingToBackUpBeforeTheLibraryExists() {
        XCTAssertThrowsError(try KeyLibraryBackup.makeBackup(of: work.appendingPathComponent("none"),
                                                             into: backups, station: "x")) {
            XCTAssertEqual($0 as? KeyLibraryBackup.BackupError, .nothingToBackUp)
        }
    }

    // MARK: Pruning

    func testPruningKeepsTheNewestOfThisStationsBackupsAndNoOneElses() throws {
        try fm.createDirectory(at: backups, withIntermediateDirectories: true)
        let mine = ["2026-11-01-0900", "2026-11-03-0900", "2026-11-02-0900", "2026-11-04-0900"]
            .map { "KeyManagement-Backup-Studio-\($0).zip" }
        let others = ["KeyManagement-Backup-Studio-Laptop-2026-10-01-0900.zip",
                      "KeyManagement-Backup-Booth-2026-10-01-0900.zip",
                      "KeyManagement-Backup-Studio-notes.zip",
                      "Something else.zip"]
        for name in mine + others { try Data().write(to: backups.appendingPathComponent(name)) }

        let removed = KeyLibraryBackup.prune(folder: backups, keep: 2, station: "Studio")

        XCTAssertEqual(Set(removed.map(\.lastPathComponent)),
                       ["KeyManagement-Backup-Studio-2026-11-01-0900.zip", "KeyManagement-Backup-Studio-2026-11-02-0900.zip"])
        let left = Set(try fm.contentsOfDirectory(atPath: backups.path))
        XCTAssertEqual(left, Set(others + ["KeyManagement-Backup-Studio-2026-11-03-0900.zip",
                                           "KeyManagement-Backup-Studio-2026-11-04-0900.zip"]))
    }

    // MARK: Restoring

    func testARestoreBringsBackWhatWasLostAndKeepsWhatWasDoneSince() throws {
        let store = makeStore()
        let lost = KeySite(name: "Prisma")
        let edited = KeySite(name: "Folio")
        try store.upsert(lost)
        try store.upsert(edited)
        let zip = try KeyLibraryBackup.makeBackup(of: store.root, into: backups, station: store.station, date: clock)

        clock += 3_600
        try store.removeSite(id: lost.id)
        var folio = try XCTUnwrap(store.library.site(id: edited.id))
        folio.city = "Riverside"
        try store.upsert(folio)
        let added = KeySite(name: "Vérité")
        try store.upsert(added)

        clock += 3_600
        let report = try KeyLibraryBackup.restore(from: zip, mergingInto: store.root, station: store.station, now: clock)
        XCTAssertTrue(report.localChanged)
        store.reload()

        XCTAssertNotNil(store.library.site(id: lost.id), "the deleted site is back")
        XCTAssertEqual(store.library.site(id: lost.id)?.updatedAt, clock,
                       "stamped now, so its tombstone at other stations does not bury it again")
        XCTAssertFalse(fm.fileExists(atPath: store.root.appendingPathComponent("Tombstones/\(lost.id.uuidString).json").path))
        XCTAssertEqual(store.library.site(id: edited.id)?.city, "Riverside", "a newer edit is not undone")
        XCTAssertNotNil(store.library.site(id: added.id), "what was added since stays")
    }

    func testRestoringSomethingThatIsNotABackupChangesNothing() throws {
        let store = makeStore()
        try store.upsert(KeySite(name: "Prisma"))
        let junk = work.appendingPathComponent("Junk", isDirectory: true)
        try fm.createDirectory(at: junk, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: junk.appendingPathComponent("notes.txt"))
        let zip = work.appendingPathComponent("junk.zip")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-c", "-k", "--keepParent", junk.path, zip.path]
        try p.run()
        p.waitUntilExit()

        XCTAssertThrowsError(try KeyLibraryBackup.restore(from: zip, mergingInto: store.root, station: "x")) {
            XCTAssertEqual($0 as? KeyLibraryBackup.BackupError, .notABackup)
        }
        store.reload()
        XCTAssertEqual(store.library.sites.map(\.name), ["Prisma"])
    }
}
