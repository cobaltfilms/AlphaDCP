import XCTest
@testable import AlphaDCPApp
@testable import AlphaDCPKit

/// Exporting the signer from one station and importing it on another,
/// without the panels. Both "stations" are temporary folders and the install
/// step is a stand-in that records what it was given, so the real signer
/// store and `DCPSigner.importChain` are never touched.
final class SignerTransferTests: XCTestCase {

    private var work: URL!
    private let fm = FileManager.default
    private let passphrase = "projection booth four"

    override func setUpWithError() throws {
        work = fm.temporaryDirectory
            .appendingPathComponent("SignerTransferTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: work)
    }

    // MARK: Fixture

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

    /// A signer store with a root, an intermediate, a leaf and its key.
    private func makeSigner(_ name: String, cn: String) throws -> URL {
        let dir = work.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for (file, subject) in [("root", ".root.\(cn)"), ("intermediate", ".ca.\(cn)"), ("leaf", cn)] {
            XCTAssertEqual(try openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes",
                                        "-keyout", "\(name)/\(file).key", "-out", "\(name)/\(file).pem",
                                        "-days", "30", "-subj", "/O=Test Facility/CN=\(subject)"]), 0)
        }
        return dir
    }

    /// Records each install and, like `DCPSigner.importChain`, writes the
    /// files into the store; `fail` makes it throw after clearing the store,
    /// which is what the real one does on a key/certificate mismatch.
    final class InstallRecorder: @unchecked Sendable {
        var calls: [[URL]] = []
        var permissions: [String: Int] = [:]
        var fail = false
    }

    struct InstallFailed: Error {}

    private func transfer(store: URL, temporary: URL, recorder: InstallRecorder,
                          changes: ChangeCounter = ChangeCounter()) -> SignerTransfer {
        SignerTransfer(
            signerDirectory: store,
            prepareSigner: {},
            installChain: { urls in
                recorder.calls.append(urls)
                for url in urls {
                    let mode = (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]
                                as? NSNumber)?.intValue ?? -1
                    recorder.permissions[url.lastPathComponent] = mode
                }
                try? FileManager.default.removeItem(at: store)
                try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
                if recorder.fail { throw InstallFailed() }
                for url in urls {
                    try FileManager.default.copyItem(at: url, to: store.appendingPathComponent(url.lastPathComponent))
                }
            },
            temporaryParent: temporary,
            signerDidChange: { changes.count += 1 })
    }

    final class ChangeCounter: @unchecked Sendable {
        var count = 0
    }

    private func filesContainingPrivateKey(under dir: URL) -> [String] {
        let walker = fm.enumerator(at: dir, includingPropertiesForKeys: nil)
        var hits: [String] = []
        while let url = walker?.nextObject() as? URL {
            if let text = try? String(contentsOf: url, encoding: .utf8), text.contains("PRIVATE KEY") {
                hits.append(url.lastPathComponent)
            }
        }
        return hits
    }

    // MARK: Round trip

    func testASignerExportedAtOneStationIsInstalledAtAnother() throws {
        let stationA = try makeSigner("StationA", cn: "CS.facility.leaf")
        let stationB = try makeSigner("StationB", cn: "CS.other.leaf")
        let stick = work.appendingPathComponent("Stick", isDirectory: true)
        let temporary = work.appendingPathComponent("tmp", isDirectory: true)
        for dir in [stick, temporary] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let recorder = InstallRecorder()

        let file = stick.appendingPathComponent(SignerPackage.suggestedFileName(organization: "Test Facility"))
        try transfer(store: stationA, temporary: temporary, recorder: recorder)
            .export(passphrase: passphrase, confirmation: passphrase, to: file, excluding: [])

        XCTAssertEqual(filesContainingPrivateKey(under: stick), [], "the export holds no plaintext")
        XCTAssertEqual(try (fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let atB = transfer(store: stationB, temporary: temporary, recorder: recorder)
        let contents = try atB.open(file, passphrase: passphrase)
        try atB.install(contents)

        XCTAssertEqual(recorder.calls.count, 1)
        // The fixture is a chain with its CA keys and no `.imported` marker —
        // generated here, as far as anyone can tell — so the keys travel too.
        XCTAssertEqual(Set(recorder.calls[0].map(\.lastPathComponent)),
                       ["leaf.key", "leaf.pem", "intermediate.pem", "root.pem", "root.key", "intermediate.key"])
        XCTAssertEqual(Set(recorder.permissions.values), [0o600])
        for name in ["leaf.key", "leaf.pem", "intermediate.pem", "root.pem"] {
            XCTAssertEqual(try Data(contentsOf: stationB.appendingPathComponent(name)),
                           try Data(contentsOf: stationA.appendingPathComponent(name)), name)
        }
        // The decrypted PEMs existed only for the install.
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: temporary.path), [])
        for url in recorder.calls[0] { XCTAssertFalse(fm.fileExists(atPath: url.path)) }
        // The signer B had is kept beside the store, owner-only, and can be
        // put back.
        let atBAgain = transfer(store: stationB, temporary: temporary, recorder: recorder)
        let replaced = atBAgain.replacedSigners()
        XCTAssertEqual(replaced.map(\.commonName), ["CS.other.leaf"])
        let kept = try XCTUnwrap(replaced.first).folder
        XCTAssertEqual(try (fm.attributesOfItem(atPath: kept.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertTrue(kept.lastPathComponent.hasPrefix("."), "hidden beside the store")
    }

    /// An import on the wrong station, or of the wrong file, must not cost
    /// the private key every DKDM addressed to this station opens with.
    func testAReplacedSignerCanBeRestored() throws {
        let stationA = try makeSigner("StationA", cn: "CS.facility.leaf")
        let stationB = try makeSigner("StationB", cn: "CS.bought-from-a-ca.leaf")
        let temporary = work.appendingPathComponent("tmp", isDirectory: true)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: true)
        let originalKey = try Data(contentsOf: stationB.appendingPathComponent("leaf.key"))
        let atB = transfer(store: stationB, temporary: temporary, recorder: InstallRecorder())

        try atB.install(try SignerPackage.Contents.read(fromSignerDirectory: stationA),
                        at: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertNotEqual(try Data(contentsOf: stationB.appendingPathComponent("leaf.key")), originalKey)

        let replaced = try XCTUnwrap(atB.replacedSigners().first)
        try atB.restore(replaced, at: Date(timeIntervalSince1970: 1_800_000_060))

        XCTAssertEqual(try Data(contentsOf: stationB.appendingPathComponent("leaf.key")), originalKey)
        // The facility signer it displaced is kept in turn.
        XCTAssertEqual(atB.replacedSigners().map(\.commonName), ["CS.facility.leaf"])
    }

    // MARK: Nothing changes when it fails

    func testAWrongPassphraseInstallsNothing() throws {
        let stationA = try makeSigner("StationA", cn: "CS.facility.leaf")
        let stationB = try makeSigner("StationB", cn: "CS.other.leaf")
        let temporary = work.appendingPathComponent("tmp", isDirectory: true)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: true)
        let recorder = InstallRecorder()
        let file = work.appendingPathComponent("signer.alphadcpsigner")
        try transfer(store: stationA, temporary: temporary, recorder: recorder)
            .export(passphrase: passphrase, confirmation: passphrase, to: file, excluding: [])
        let before = try Data(contentsOf: stationB.appendingPathComponent("leaf.key"))

        XCTAssertThrowsError(try transfer(store: stationB, temporary: temporary, recorder: recorder)
            .open(file, passphrase: "projection booth five")) { error in
            XCTAssertEqual(error as? SignerPackage.PackageError, .wrongPassphraseOrDamaged)
        }
        XCTAssertTrue(recorder.calls.isEmpty)
        XCTAssertEqual(try Data(contentsOf: stationB.appendingPathComponent("leaf.key")), before)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: temporary.path), [])
    }

    func testAFailedInstallPutsThePreviousSignerBack() throws {
        let stationA = try makeSigner("StationA", cn: "CS.facility.leaf")
        let stationB = try makeSigner("StationB", cn: "CS.other.leaf")
        let temporary = work.appendingPathComponent("tmp", isDirectory: true)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: true)
        let recorder = InstallRecorder()
        let contents = try SignerPackage.Contents.read(fromSignerDirectory: stationA)
        let names = try fm.contentsOfDirectory(atPath: stationB.path).sorted()
        let before = try names.map { try Data(contentsOf: stationB.appendingPathComponent($0)) }

        recorder.fail = true
        XCTAssertThrowsError(try transfer(store: stationB, temporary: temporary, recorder: recorder).install(contents))

        XCTAssertEqual(try fm.contentsOfDirectory(atPath: stationB.path).sorted(), names)
        XCTAssertEqual(try names.map { try Data(contentsOf: stationB.appendingPathComponent($0)) }, before)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: temporary.path), [])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: work.path).filter { $0.contains("-replaced-") }, [],
                       "nothing was replaced, so nothing is kept")
    }

    /// On a station with no signer yet, a failed install must not leave the
    /// other station's key in the store: `DCPSigner.shared()` would build a
    /// self-signed chain around it.
    func testAFailedInstallOnAStationWithNoSignerLeavesNoStore() throws {
        let stationA = try makeSigner("StationA", cn: "CS.facility.leaf")
        let fresh = work.appendingPathComponent("Fresh", isDirectory: true)
        let temporary = work.appendingPathComponent("tmp", isDirectory: true)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: true)
        let recorder = InstallRecorder()
        recorder.fail = true

        XCTAssertThrowsError(try transfer(store: fresh, temporary: temporary, recorder: recorder)
            .install(try SignerPackage.Contents.read(fromSignerDirectory: stationA)))

        XCTAssertFalse(fm.fileExists(atPath: fresh.path))
    }

    func testAStationWithNoSignerYetGetsTheImportedOne() throws {
        let stationA = try makeSigner("StationA", cn: "CS.facility.leaf")
        let fresh = work.appendingPathComponent("Fresh", isDirectory: true)
        let temporary = work.appendingPathComponent("tmp", isDirectory: true)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: true)
        let recorder = InstallRecorder()
        try transfer(store: fresh, temporary: temporary, recorder: recorder)
            .install(try SignerPackage.Contents.read(fromSignerDirectory: stationA))
        XCTAssertEqual(try Data(contentsOf: fresh.appendingPathComponent("leaf.key")),
                       try Data(contentsOf: stationA.appendingPathComponent("leaf.key")))
    }

    // MARK: Refusals before any work

    func testPassphrasesMustAgreeAndBeLongEnough() throws {
        let stationA = try makeSigner("StationA", cn: "CS.facility.leaf")
        let recorder = InstallRecorder()
        let atA = transfer(store: stationA, temporary: work, recorder: recorder)
        let file = work.appendingPathComponent("signer.alphadcpsigner")

        XCTAssertThrowsError(try atA.export(passphrase: "short", confirmation: "short", to: file, excluding: [])) {
            XCTAssertEqual($0 as? SignerPackage.PackageError, .passphraseTooShort(minimum: 12))
        }
        XCTAssertThrowsError(try atA.export(passphrase: passphrase, confirmation: passphrase + " ",
                                            to: file, excluding: [])) {
            XCTAssertEqual($0 as? SignerTransfer.TransferError, .passphrasesDiffer)
        }
        XCTAssertFalse(fm.fileExists(atPath: file.path))
    }

    func testTheFileIsNeverWrittenIntoTheLibraryTheSharedFolderOrABackupFolder() throws {
        let stationA = try makeSigner("StationA", cn: "CS.facility.leaf")
        let library = work.appendingPathComponent("Library", isDirectory: true)
        let shared = work.appendingPathComponent("Shared", isDirectory: true)
        let backups = work.appendingPathComponent("Backups", isDirectory: true)
        for dir in [library, shared, backups] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let atA = transfer(store: stationA, temporary: work, recorder: InstallRecorder())

        for dir in [library, shared, backups, stationA] {
            let file = dir.appendingPathComponent("signer.alphadcpsigner")
            XCTAssertThrowsError(try atA.export(passphrase: passphrase, confirmation: passphrase, to: file,
                                                excluding: [library, shared, backups])) {
                XCTAssertEqual($0 as? SignerTransfer.TransferError, .forbiddenDestination)
            }
            XCTAssertFalse(fm.fileExists(atPath: file.path), dir.lastPathComponent)
        }
    }

    // MARK: Every replacement is kept, and noticed

    /// The signer sheet's own import and Regenerate go through the same
    /// set-aside as an import from another station: a failure changes
    /// nothing, a success keeps the signer it replaced.
    func testReplacingTheSignerKeepsTheOldOneOrPutsItBack() throws {
        let store = try makeSigner("Store", cn: "CS.bought-from-a-ca.leaf")
        let original = try Data(contentsOf: store.appendingPathComponent("leaf.key"))
        let changes = ChangeCounter()
        let atStore = transfer(store: store, temporary: work, recorder: InstallRecorder(), changes: changes)

        struct WrongPEMs: Error {}
        XCTAssertThrowsError(try atStore.replacing(at: Date(timeIntervalSince1970: 1_800_000_000)) {
            // What `DCPSigner.importChain` leaves when the key does not
            // match: a fresh store, half written.
            try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
            try Data("half".utf8).write(to: store.appendingPathComponent("leaf.key"))
            throw WrongPEMs()
        })
        XCTAssertEqual(try Data(contentsOf: store.appendingPathComponent("leaf.key")), original)
        XCTAssertEqual(atStore.replacedSigners(), [])
        XCTAssertEqual(changes.count, 0)

        try atStore.replacing(at: Date(timeIntervalSince1970: 1_800_000_060)) {
            _ = try makeSigner("Store", cn: "CS.regenerated.leaf")
        }
        XCTAssertEqual(atStore.replacedSigners().map(\.commonName), ["CS.bought-from-a-ca.leaf"])
        XCTAssertEqual(changes.count, 1)
    }

    /// Restoring a replaced signer is a change of signer like an install:
    /// what follows the installed leaf — the organization a self-signed
    /// chain is reissued under — is brought into line.
    func testARestoreIsAnnouncedLikeAnInstall() throws {
        let stationA = try makeSigner("StationA", cn: "CS.facility.leaf")
        let stationB = try makeSigner("StationB", cn: "CS.own.leaf")
        let changes = ChangeCounter()
        let atB = transfer(store: stationB, temporary: work, recorder: InstallRecorder(), changes: changes)

        try atB.install(try SignerPackage.Contents.read(fromSignerDirectory: stationA),
                        at: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(changes.count, 1)
        try atB.restore(try XCTUnwrap(atB.replacedSigners().first), at: Date(timeIntervalSince1970: 1_800_000_060))
        XCTAssertEqual(changes.count, 2)
    }

    /// A signer imported from a CA carries no CA keys, and is installed as
    /// an imported chain.
    func testAnImportedChainTravelsWithoutCAKeys() throws {
        let stationA = try makeSigner("StationA", cn: "CS.facility.leaf")
        try Data("1".utf8).write(to: stationA.appendingPathComponent(".imported"))
        let fresh = work.appendingPathComponent("Fresh", isDirectory: true)
        let recorder = InstallRecorder()
        try transfer(store: fresh, temporary: work, recorder: recorder)
            .install(try SignerPackage.Contents.read(fromSignerDirectory: stationA))
        XCTAssertEqual(Set(recorder.calls[0].map(\.lastPathComponent)),
                       ["leaf.key", "leaf.pem", "intermediate.pem", "root.pem"])
    }
}
