import XCTest
import AlphaSubDCPWrite
@testable import AlphaDCPKit

/// The key-management address book: what it reads out of a certificate, how a
/// cinema's CERTS folder becomes a site, and the date rules that decide
/// whether a KDM will work at the booth.
///
/// Certificates are made on the spot with the system's LibreSSL, so the tests
/// carry no fixture that can quietly expire.
@MainActor
final class KeyLibraryTests: XCTestCase {

    private var work: URL!

    override func setUpWithError() throws {
        work = FileManager.default.temporaryDirectory
            .appendingPathComponent("KeyLibraryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: work)
    }

    // MARK: Certificate fixtures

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

    /// A root CA and a projector leaf it signed, the shape a cinema sends.
    private func makeChain(name: String, days: Int = 365) throws -> (leaf: URL, root: URL) {
        let ext = work.appendingPathComponent("\(name).ext")
        try """
        [ ca ]
        basicConstraints = critical,CA:TRUE
        keyUsage = keyCertSign
        [ leaf ]
        basicConstraints = critical,CA:FALSE
        keyUsage = digitalSignature,keyEncipherment
        """.write(to: ext, atomically: true, encoding: .utf8)

        let rootKey = "\(name)-root.key", rootPEM = "\(name)-root.pem"
        let leafKey = "\(name)-leaf.key", leafCSR = "\(name)-leaf.csr", leafPEM = "\(name)-leaf.pem"
        XCTAssertEqual(try openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes",
                                    "-keyout", rootKey, "-out", rootPEM, "-days", "3650",
                                    "-subj", "/O=Test Cinema/CN=.root.\(name)"]), 0, "root")
        // LibreSSL's `req -x509` ignores -extfile; sign the CA again with x509
        // so it carries Basic Constraints CA:TRUE.
        XCTAssertEqual(try openssl(["x509", "-in", rootPEM, "-signkey", rootKey,
                                    "-out", rootPEM, "-days", "3650",
                                    "-extfile", ext.path, "-extensions", "ca"]), 0, "root ext")
        XCTAssertEqual(try openssl(["req", "-new", "-newkey", "rsa:2048", "-nodes",
                                    "-keyout", leafKey, "-out", leafCSR,
                                    "-subj", "/O=Test Cinema/CN=SM.TEST.\(name)/dnQualifier=dnq\(name)="]), 0, "csr")
        XCTAssertEqual(try openssl(["x509", "-req", "-in", leafCSR, "-CA", rootPEM,
                                    "-CAkey", rootKey, "-CAcreateserial", "-out", leafPEM,
                                    "-days", "\(days)", "-extfile", ext.path,
                                    "-extensions", "leaf"]), 0, "leaf")
        return (work.appendingPathComponent(leafPEM), work.appendingPathComponent(rootPEM))
    }

    /// CERTS/<screen>/{leaf, chain, root} for each screen.
    private func makeCertsFolder(_ screens: [String]) throws -> URL {
        let certs = work.appendingPathComponent("Prisma", isDirectory: true)
        for screen in screens {
            let (leaf, root) = try makeChain(name: screen.replacingOccurrences(of: " ", with: ""))
            let dir = certs.appendingPathComponent(screen, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: leaf, to: dir.appendingPathComponent("projector.cert.pem"))
            try FileManager.default.copyItem(at: root, to: dir.appendingPathComponent("root.pem"))
            let chain = try String(contentsOf: leaf, encoding: .utf8) + String(contentsOf: root, encoding: .utf8)
            try chain.write(to: dir.appendingPathComponent("projector.chain.pem"), atomically: true, encoding: .utf8)
        }
        return certs
    }

    // MARK: Reading a certificate

    func testReadsTheFieldsABoothIsIdentifiedBy() throws {
        let (leaf, root) = try makeChain(name: "S1", days: 100)
        let info = try XCTUnwrap(CertificateInfo.read(leaf))
        XCTAssertEqual(info.commonName, "SM.TEST.S1")
        XCTAssertEqual(info.organization, "Test Cinema")
        XCTAssertEqual(info.dnQualifier, "dnqS1=")
        XCTAssertFalse(info.isCertificateAuthority)
        XCTAssertEqual(Data(base64Encoded: info.thumbprint)?.count, 20, "SHA-1, base64")
        let notAfter = try XCTUnwrap(info.notAfter)
        XCTAssertEqual(notAfter.timeIntervalSinceNow / 86_400, 100, accuracy: 1)

        XCTAssertTrue(try XCTUnwrap(CertificateInfo.read(root)).isCertificateAuthority)
    }

    func testExpiryWarnsAMonthAhead() {
        let now = Date()
        func info(_ days: Double) -> CertificateInfo {
            CertificateInfo(commonName: "x", thumbprint: "t",
                            notBefore: now.addingTimeInterval(-86_400),
                            notAfter: now.addingTimeInterval(days * 86_400))
        }
        XCTAssertEqual(info(200).expiry(at: now), .valid)
        XCTAssertEqual(info(10.5).expiry(at: now), .expiresSoon(days: 10))
        XCTAssertEqual(info(-1).expiry(at: now), .expired)
    }

    // MARK: Importing a CERTS folder

    func testACertsFolderBecomesOneSiteWithADevicePerScreen() throws {
        let certs = try makeCertsFolder(["Salle 1", "Salle 2"])
        let store = KeyLibraryStore(root: work.appendingPathComponent("lib"))

        let (site, report) = try store.importSite(fromFolder: certs)

        XCTAssertEqual(site.name, "Prisma")
        XCTAssertEqual(site.devices.map(\.name).sorted(), ["Salle 1", "Salle 2"])
        XCTAssertEqual(site.devices.map(\.originalFilename).sorted(),
                       ["projector.cert.pem", "projector.cert.pem"])
        // The root of each screen is a CA, and the chain file repeats the leaf.
        XCTAssertEqual(report.skipped.count, 4, "\(report.skipped)")
        for device in site.devices {
            XCTAssertTrue(FileManager.default.fileExists(atPath: store.certificateURL(for: device).path))
        }

        // It is on disk, not just in memory.
        let reopened = KeyLibraryStore(root: store.root)
        XCTAssertEqual(reopened.library.sites.first?.devices.count, 2)
    }

    func testTheSameProjectorIsNeverAddedTwice() throws {
        let certs = try makeCertsFolder(["Salle 1"])
        let store = KeyLibraryStore(root: work.appendingPathComponent("lib"))
        let (site, _) = try store.importSite(fromFolder: certs)

        let other = KeySite(name: "Elsewhere")
        try store.upsert(other)
        let report = try store.addCertificates([certs], to: other.id)

        XCTAssertTrue(report.added.isEmpty)
        XCTAssertTrue(report.skipped.contains { $0.reason.contains(site.name) },
                      "says where the projector already is: \(report.skipped)")
        XCTAssertEqual(store.library.site(id: other.id)?.devices.count, 0)
    }

    // A record still on its way from another station may name the file, so
    // it outlives the site by the grace period — and not by more.
    func testRemovingASiteRemovesItsCertificatesOnceTheyAreAMonthOld() throws {
        let store = KeyLibraryStore(root: work.appendingPathComponent("lib"))
        let (site, _) = try store.importSite(fromFolder: try makeCertsFolder(["Salle 1"]))
        let file = store.certificateURL(for: site.devices[0])

        try store.removeSite(id: site.id)

        XCTAssertTrue(store.library.sites.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "fresh: kept for now")

        store.now = { Date().addingTimeInterval(31 * 86_400) }
        XCTAssertEqual(store.removeUnusedFiles(), [file.lastPathComponent])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: Naming what is issued

    func testAnAddressBookKDMIsNamedAfterTheSiteTheScreenAndTheCinemasFile() throws {
        let store = KeyLibraryStore(root: work.appendingPathComponent("lib"))
        let (site, _) = try store.importSite(fromFolder: try makeCertsFolder(["Salle 1"]))
        let target = store.target(for: site.devices[0], in: site)

        let out = DCPKDMTargets.outputURL(for: target, contentTitle: "Film",
                                          in: URL(fileURLWithPath: "/out"))

        XCTAssertEqual(out.path, "/out/Film_Prisma — Salle 1/KDM_Film@projector.cert.pem.kdm.xml")
        XCTAssertEqual(target.certificate, store.certificateURL(for: site.devices[0]))
    }

    // MARK: Received DKDMs

    func testTheSameDKDMDroppedTwiceIsKeptOnce() throws {
        let store = KeyLibraryStore(root: work.appendingPathComponent("lib"))
        let file = work.appendingPathComponent("dkdm.xml")
        try Data("<DKDM/>".utf8).write(to: file)
        var parses = 0
        let parse: (URL) throws -> KeyLibraryStore.DKDMSummary = { _ in
            parses += 1
            return .init(contentTitle: "Film", cplID: UUID(), notBefore: Date(),
                         notAfter: Date().addingTimeInterval(86_400), keyCount: 2,
                         recipientSubject: "CN=us")
        }

        XCTAssertTrue(try store.addReceivedDKDM(at: file, parse: parse).isNew)
        XCTAssertFalse(try store.addReceivedDKDM(at: file, parse: parse).isNew)
        XCTAssertEqual(store.library.receivedDKDMs.count, 1)
        XCTAssertEqual(parses, 1)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: store.fileURL(for: store.library.receivedDKDMs[0]).path))
    }

    func testAFileThatIsNotADKDMForUsIsNotKept() throws {
        let store = KeyLibraryStore(root: work.appendingPathComponent("lib"))
        let file = work.appendingPathComponent("other.xml")
        try Data("<KDM/>".utf8).write(to: file)
        struct NotOurs: Error {}
        XCTAssertThrowsError(try store.addReceivedDKDM(at: file) { _ in throw NotOurs() })
        XCTAssertTrue(store.library.receivedDKDMs.isEmpty)
    }

    // MARK: Date rules

    private let day: TimeInterval = 86_400

    func testAWindowPastTheCertificatesEndWarnsAndOneAfterItBlocks() {
        let now = Date()
        let cert = CertificateInfo(commonName: "x", thumbprint: "t",
                                   notBefore: now.addingTimeInterval(-day),
                                   notAfter: now.addingTimeInterval(5 * day))

        let running = KeyIssueCheck.recipient(cert, notBefore: now, notAfter: now.addingTimeInterval(10 * day))
        XCTAssertEqual(running.map(\.severity), [.warning])
        XCTAssertFalse(KeyIssueCheck.isBlocking(running))

        let later = KeyIssueCheck.recipient(cert, notBefore: now.addingTimeInterval(6 * day),
                                            notAfter: now.addingTimeInterval(10 * day))
        XCTAssertTrue(KeyIssueCheck.isBlocking(later))
    }

    func testAKDMCannotOutliveTheDKDMItWasIssuedFrom() {
        let now = Date()
        let source = now...now.addingTimeInterval(7 * day)

        XCTAssertTrue(KeyIssueCheck.window(notBefore: now, notAfter: now.addingTimeInterval(7 * day),
                                           sourceWindow: source).isEmpty)
        let tooLong = KeyIssueCheck.window(notBefore: now, notAfter: now.addingTimeInterval(8 * day),
                                           sourceWindow: source)
        XCTAssertEqual(tooLong.map(\.reason), [.endsAfterSource(sourceEnd: source.upperBound)])

        let (from, to) = KeyIssueCheck.clamp(notBefore: now.addingTimeInterval(-day),
                                             notAfter: now.addingTimeInterval(9 * day), into: source)
        XCTAssertEqual(from, source.lowerBound)
        XCTAssertEqual(to, source.upperBound)
    }

    func testAKDMForACertificateAuthorityIsBlocked() {
        let now = Date()
        let ca = CertificateInfo(commonName: "root", thumbprint: "t", isCertificateAuthority: true)
        XCTAssertTrue(KeyIssueCheck.isBlocking(
            KeyIssueCheck.recipient(ca, notBefore: now, notAfter: now.addingTimeInterval(day))))
    }

    // MARK: Format

    func testALibraryMissingNewerFieldsStillOpens() throws {
        let json = #"{"sites":[{"id":"\#(UUID().uuidString)","name":"Prisma"}]}"#
        let lib = try KeyLibraryStore.decoder.decode(KeyLibrary.self, from: Data(json.utf8))
        XCTAssertEqual(lib.sites.first?.name, "Prisma")
        XCTAssertEqual(lib.sites.first?.kind, .cinema)
        XCTAssertTrue(lib.history.isEmpty)
    }

    func testAnUnreadableLibraryIsSetAsideNotOverwritten() throws {
        let root = work.appendingPathComponent("lib")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: root.appendingPathComponent("KeyLibrary.json"))

        let store = KeyLibraryStore(root: root)
        try store.upsert(KeySite(name: "New"))

        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertTrue(names.contains { $0.hasPrefix("KeyLibrary-unreadable-") }, "\(names)")
    }
}
