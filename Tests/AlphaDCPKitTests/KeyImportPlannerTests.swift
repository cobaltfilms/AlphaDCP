import XCTest
@testable import AlphaDCPKit

/// What a CERTS folder becomes: one cinema with a subfolder per screen, or a
/// distributor's folder with a subfolder per cinema and a lab or two among
/// them. The heuristics are tested on their own first, then the whole import
/// on certificates made on the spot with the system's LibreSSL.
@MainActor
final class KeyImportPlannerTests: XCTestCase {

    private var work: URL!

    override func setUpWithError() throws {
        work = FileManager.default.temporaryDirectory
            .appendingPathComponent("KeyImportPlannerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: work)
    }

    private func info(_ cn: String) -> CertificateInfo {
        CertificateInfo(commonName: cn, thumbprint: UUID().uuidString)
    }

    // MARK: Names

    func testALeadingDateIsStrippedAndKept() throws {
        let (name, date) = KeyImportPlanner.strippingDate("20260429_CXB")
        XCTAssertEqual(name, "CXB")
        let d = try XCTUnwrap(date)
        XCTAssertEqual([d.year, d.month, d.day], [2026, 4, 29])
        XCTAssertEqual(KeyImportPlanner.receivedNote(d), "Certificates received 2026-04-29")

        XCTAssertEqual(KeyImportPlanner.strippingDate("19991231 - Old Prisma").name, "Old Prisma")
        XCTAssertEqual(KeyImportPlanner.strippingDate("20260429-Folio").name, "Folio")
    }

    func testANameWithoutADateIsLeftAlone() {
        for name in ["CXB", "2026 Prisma", "20260429", "20260429_", "21260429_X", "Prisma 20260429"] {
            let (stripped, date) = KeyImportPlanner.strippingDate(name)
            XCTAssertEqual(stripped, name, name)
            XCTAssertNil(date, name)
        }
    }

    func testAnImpossibleDateIsStrippedButNotRecorded() {
        let (name, date) = KeyImportPlanner.strippingDate("20261399_Prisma")
        XCTAssertEqual(name, "Prisma")
        XCTAssertNil(date)
    }

    func testScreenNamesAreRecognised() {
        for name in ["Salle 1", "salle12", "Screen 3 — IMAX", "SC02", "Écran 4", "ecran 2",
                     "Aud 12", "Auditorium 1", "Saal 2", "Sala 5", "Zaal 1", "Kino 3",
                     "7", "Screen_4", "20260429_Salle 1",
                     // Named screens, and what a one-screen cinema files its
                     // two certificates under.
                     "Salle Bleue", "Salle Rouge", "Grande Salle", "Kleiner Saal", "Screen Gold",
                     "Projector", "Projecteur", "Server", "Serveur", "IMB", "SMS", "Media Block",
                     "Barco", "Doremi IMS1000", "Christie_CP4230"] {
            XCTAssertTrue(KeyImportPlanner.looksLikeScreen(name), name)
        }
        for name in ["CXB", "Prisma", "Cinema A Northtown", "Saturne", "Gridlab", "3D Lab", "Kino Orbit",
                     "Necropolis", "Imbiss"] {
            XCTAssertFalse(KeyImportPlanner.looksLikeScreen(name), name)
        }
    }

    // MARK: Proposing

    private let root = URL(fileURLWithPath: "/certs/20260501_Distributor", isDirectory: true)

    func testSubfoldersNamedLikePlacesBecomeASiteEach() throws {
        let found: [KeyImportPlanner.Found] = [
            .init(subfolder: "20260429_CXB", certificate: info("SM PR.Barco-ICMP.0000000001")),
            .init(subfolder: "20260429_CXB", certificate: info("LE SPB MD FM SM.DCP2000-…")),
            .init(subfolder: "Gridlab", certificate: info("CS.gridlab.smpte-430-2.LEAF")),
            .init(subfolder: nil, certificate: info("SM.Sony.XCT-M10.2200001")),
        ]
        let source = KeyImportPlanner.plan(folder: root, found: found)

        XCTAssertTrue(source.canSplit)
        XCTAssertEqual(source.grouping, .perSubfolder)
        XCTAssertEqual(source.sites.map(\.name), ["Distributor", "CXB", "Gridlab"])
        XCTAssertEqual(source.sites.map(\.deviceCount), [1, 2, 1])
        XCTAssertEqual(source.sites.map(\.kind), [.cinema, .cinema, .facility])
        XCTAssertEqual(source.sites.map(\.recursive), [false, true, true],
                       "the loose certificates do not reach into the other sites' folders")
        XCTAssertEqual(source.sites[1].folder.lastPathComponent, "20260429_CXB")
        XCTAssertEqual(source.sites[1].notes, "Certificates received 2026-04-29")
        XCTAssertEqual(source.sites[0].notes, "Certificates received 2026-05-01")
        XCTAssertNotNil(source.sites[2].verdict)

        XCTAssertEqual(source.single.name, "Distributor")
        XCTAssertEqual(source.single.deviceCount, 4)
        XCTAssertEqual(source.single.kind, .facility, "one lab machine makes the whole folder a lab")
    }

    func testAFolderOfScreensIsOneSite() {
        let found: [KeyImportPlanner.Found] = [
            .init(subfolder: "Salle 1", certificate: info("SM PR.Barco-ICMP.0000000001")),
            .init(subfolder: "Salle 2", certificate: info("SM PR.Barco-ICMP.0000000002")),
            .init(subfolder: "Bar", certificate: info("SM PR.Barco-ICMP.0000000003")),
        ]
        let source = KeyImportPlanner.plan(folder: URL(fileURLWithPath: "/certs/Prisma"), found: found)
        XCTAssertEqual(source.grouping, .single, "two of three named like screens")
        XCTAssertEqual(source.sites.map(\.name), ["Prisma"])
        XCTAssertEqual(source.sites[0].deviceCount, 3)
        XCTAssertTrue(source.canSplit, "the other reading is still a click away")
    }

    /// Four hundred cinemas, one of them "Kino 12": still four hundred sites
    /// by default, and the choice never disappears.
    func testOneScreenLikeNameAmongCinemasDoesNotTakeTheChoiceAway() {
        var found: [KeyImportPlanner.Found] = (1...20).map {
            .init(subfolder: "Cinema \($0) Lisboa", certificate: info("SM.x.\($0)"))
        }
        found.append(.init(subfolder: "Kino 12", certificate: info("SM.x.46")))
        found.append(.init(subfolder: "2", certificate: info("SM.x.2b")))
        let source = KeyImportPlanner.plan(folder: root, found: found)
        XCTAssertTrue(source.canSplit)
        XCTAssertEqual(source.grouping, .perSubfolder)
        XCTAssertEqual(source.sites.count, 22)
    }

    func testAOneScreenCinemasEquipmentFoldersAreOneSite() {
        for names in [["Projector", "Server"], ["Barco", "Doremi"], ["IMB", "SMS"],
                      ["Salle Bleue", "Salle Rouge", "Grande Salle"]] {
            let found = names.enumerated().map {
                KeyImportPlanner.Found(subfolder: $1, certificate: info("SM.x.\($0)"))
            }
            let source = KeyImportPlanner.plan(folder: URL(fileURLWithPath: "/certs/Prisma"), found: found)
            XCTAssertEqual(source.grouping, .single, "\(names)")
            XCTAssertEqual(source.sites.map(\.name), ["Prisma"], "\(names)")
        }
    }

    func testOneSubfolderIsOneSite() {
        let found: [KeyImportPlanner.Found] = [
            .init(subfolder: "CXB", certificate: info("SM PR.Barco-ICMP.0000000001")),
            .init(subfolder: nil, certificate: info("SM.Sony.XCT-M10.2200001")),
        ]
        XCTAssertFalse(KeyImportPlanner.plan(folder: root, found: found).canSplit)
    }

    func testNothingRecognisableFallsBackToTheDefaultKind() {
        let found = [KeyImportPlanner.Found(subfolder: nil, certificate: info("Projector 1"))]
        let source = KeyImportPlanner.plan(folder: root, found: found, defaultKind: .facility)
        XCTAssertEqual(source.single.kind, .facility)
        XCTAssertNil(source.single.verdict)
    }

    func testTheSheetsToggleAppliesToEveryFolderThatCanSplit() {
        let distributor = KeyImportPlanner.plan(folder: root, found: [
            .init(subfolder: "A", certificate: info("SM.x.1")),
            .init(subfolder: "B", certificate: info("SM.x.2")),
        ])
        let cinema = KeyImportPlanner.plan(folder: URL(fileURLWithPath: "/certs/Prisma"), found: [
            .init(subfolder: "Salle 1", certificate: info("SM.x.3")),
        ])
        var plan = KeyImportPlan(sources: [distributor, cinema])
        XCTAssertTrue(plan.canSplit)
        XCTAssertEqual(plan.grouping, .perSubfolder)
        XCTAssertEqual(plan.sites.map(\.name), ["A", "B", "Prisma"])

        plan.grouping = .single
        XCTAssertEqual(plan.sites.map(\.name), ["Distributor", "Prisma"])

        let id = plan.sites[1].id
        plan.update(id) { $0.name = "Prisma Bruxelles" }
        XCTAssertEqual(plan.sites[1].name, "Prisma Bruxelles")
    }

    // MARK: On disk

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

    /// A leaf with this CommonName and the root that signed it, written into
    /// `dir` as cert.pem and root.pem — the shape a booth sends.
    private func writeCertificate(cn: String, into dir: URL, stem: String = "cert") throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tag = UUID().uuidString.prefix(8)
        let ext = work.appendingPathComponent("\(tag).ext")
        try """
        [ ca ]
        basicConstraints = critical,CA:TRUE
        keyUsage = keyCertSign
        [ leaf ]
        basicConstraints = critical,CA:FALSE
        keyUsage = digitalSignature,keyEncipherment
        """.write(to: ext, atomically: true, encoding: .utf8)
        let rootKey = "\(tag)-root.key", rootPEM = "\(tag)-root.pem"
        let leafKey = "\(tag)-leaf.key", leafCSR = "\(tag)-leaf.csr", leafPEM = "\(tag)-leaf.pem"
        XCTAssertEqual(try openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes",
                                    "-keyout", rootKey, "-out", rootPEM, "-days", "3650",
                                    "-subj", "/O=Test/CN=.root.\(tag)"]), 0)
        XCTAssertEqual(try openssl(["x509", "-in", rootPEM, "-signkey", rootKey, "-out", rootPEM,
                                    "-days", "3650", "-extfile", ext.path, "-extensions", "ca"]), 0)
        XCTAssertEqual(try openssl(["req", "-new", "-newkey", "rsa:2048", "-nodes",
                                    "-keyout", leafKey, "-out", leafCSR,
                                    "-subj", "/O=Test/CN=\(cn)"]), 0)
        XCTAssertEqual(try openssl(["x509", "-req", "-in", leafCSR, "-CA", rootPEM, "-CAkey", rootKey,
                                    "-CAcreateserial", "-out", leafPEM, "-days", "365",
                                    "-extfile", ext.path, "-extensions", "leaf"]), 0)
        try FileManager.default.copyItem(at: work.appendingPathComponent(leafPEM),
                                         to: dir.appendingPathComponent("\(stem).pem"))
        try FileManager.default.copyItem(at: work.appendingPathComponent(rootPEM),
                                         to: dir.appendingPathComponent("\(stem)-root.pem"))
    }

    /// 20260501_Distributor/
    ///   20260429_CXB/Salle 1/   a Barco projector
    ///   20260429_CXB/Salle 2/   a Doremi server
    ///   Gridlab/                a content signer
    ///   loose.pem               a Sony projector
    private func makeDistributorFolder() throws -> URL {
        let folder = work.appendingPathComponent("20260501_Distributor", isDirectory: true)
        try writeCertificate(cn: "SM PR.Barco-ICMP.0000000001",
                             into: folder.appendingPathComponent("20260429_CXB/Salle 1"))
        // The serial spelt out: the elided form in the classifier tests is
        // not something to hand LibreSSL's -subj parser.
        try writeCertificate(cn: "LE SPB MD FM SM.DCP2000-240001",
                             into: folder.appendingPathComponent("20260429_CXB/Salle 2"))
        try writeCertificate(cn: "CS.gridlab.smpte-430-2.LEAF",
                             into: folder.appendingPathComponent("Gridlab"))
        try writeCertificate(cn: "SM.Sony.XCT-M10.2200001", into: folder, stem: "loose")
        return folder
    }

    func testAScannedFolderCountsDevicesNotFiles() throws {
        let plan = KeyImportPlanner.plan(folders: [try makeDistributorFolder()])
        let source = try XCTUnwrap(plan.sources.first)
        XCTAssertEqual(source.sites.map(\.name), ["Distributor", "CXB", "Gridlab"])
        XCTAssertEqual(source.sites.map(\.deviceCount), [1, 2, 1], "roots are not devices")
        XCTAssertEqual(source.sites.map(\.kind), [.cinema, .cinema, .facility])
    }

    func testImportingAPlanFilesEachSiteInItsCategory() throws {
        let store = KeyLibraryStore(root: work.appendingPathComponent("lib"), station: "Test")
        let destination = try store.createFolder(name: "Spring intake", kind: .cinema)
        var plan = KeyImportPlanner.plan(folders: [try makeDistributorFolder()])
        plan.destinationFolderID = destination.id

        let result = try store.importPlan(plan)

        XCTAssertEqual(result.sites.map(\.name), ["Distributor", "CXB", "Gridlab"])
        XCTAssertEqual(result.report.added.count, 4)
        let byName = Dictionary(uniqueKeysWithValues: result.sites.map { ($0.name, $0) })
        XCTAssertEqual(byName["Distributor"]?.devices.map(\.name), ["loose"])
        XCTAssertEqual(byName["CXB"]?.devices.map(\.name).sorted(), ["Salle 1", "Salle 2"])
        XCTAssertEqual(byName["CXB"]?.folderID, destination.id)
        XCTAssertEqual(byName["CXB"]?.notes, "Certificates received 2026-04-29")
        XCTAssertEqual(byName["Gridlab"]?.kind, .facility)
        XCTAssertNil(byName["Gridlab"]?.folderID, "a lab goes to its own category's root")

        // The same folder again: every projector is already there, so no
        // empty sites are left behind, and each skip says where it is.
        let again = try store.importPlan(KeyImportPlanner.plan(folders: [plan.sources[0].folder]))
        XCTAssertTrue(again.sites.isEmpty)
        XCTAssertEqual(again.notCreated, ["Distributor", "CXB", "Gridlab"])
        XCTAssertTrue(again.report.skipped.contains { $0.reason.contains("CXB") }, "\(again.report.skipped)")
        XCTAssertEqual(store.library.sites.count, 3)
    }

    func testImportingAsOneSiteKeepsThePathsForALaterSplit() throws {
        let store = KeyLibraryStore(root: work.appendingPathComponent("lib"), station: "Test")
        var plan = KeyImportPlanner.plan(folders: [try makeDistributorFolder()])
        plan.grouping = .single

        let result = try store.importPlan(plan)
        let site = try XCTUnwrap(result.sites.first)
        XCTAssertEqual(result.sites.count, 1)
        XCTAssertEqual(site.kind, .facility)
        XCTAssertEqual(site.devices.count, 4)

        XCTAssertEqual(site.devices.map(\.name).sorted(),
                       ["20260429_CXB/Salle 1", "20260429_CXB/Salle 2", "Gridlab", "loose"])

        // Gridlab's certificate lay directly in its folder, so its device is
        // named "Gridlab" with no "/" — a place of its own all the same. The
        // loose certificate is named after its file, and stays.
        let split = try store.splitByFolder(siteID: site.id)
        XCTAssertEqual(split.map(\.name), ["CXB", "Gridlab"])
        XCTAssertEqual(split.first?.kind, .cinema)
        XCTAssertEqual(split.first?.devices.map(\.name).sorted(), ["Salle 1", "Salle 2"])
        XCTAssertEqual(split.last?.kind, .facility)
        XCTAssertEqual(store.library.site(id: site.id)?.devices.map(\.name).sorted(), ["loose"])
    }

    /// Dist/ holds the distributor's own certificate, a flat copy of Alpha's
    /// beside Alpha's folder, and Alpha/. The preview gives the copy to
    /// Alpha, and so must the import.
    func testACertificateFoundLooseAndInACinemasFolderGoesToTheCinema() throws {
        let folder = work.appendingPathComponent("Dist", isDirectory: true)
        try writeCertificate(cn: "SM PR.Barco-ICMP.1111", into: folder.appendingPathComponent("Alpha"), stem: "x")
        try writeCertificate(cn: "SM PR.Barco-ICMP.2222", into: folder.appendingPathComponent("Beta"))
        try FileManager.default.copyItem(at: folder.appendingPathComponent("Alpha/x.pem"),
                                         to: folder.appendingPathComponent("x.pem"))
        try writeCertificate(cn: "SM.Sony.XCT-M10.3333", into: folder, stem: "zz-dist")

        let plan = KeyImportPlanner.plan(folders: [folder])
        let source = try XCTUnwrap(plan.sources.first)
        XCTAssertEqual(source.sites.map(\.name), ["Dist", "Alpha", "Beta"])
        XCTAssertEqual(source.sites.map(\.deviceCount), [1, 1, 1])

        let store = KeyLibraryStore(root: work.appendingPathComponent("lib"), station: "Test")
        let result = try store.importPlan(plan)
        XCTAssertEqual(result.sites.map(\.name), ["Dist", "Alpha", "Beta"])
        XCTAssertEqual(result.sites.map(\.devices.count), [1, 1, 1])
        let alpha = try XCTUnwrap(result.sites.first { $0.name == "Alpha" })
        XCTAssertTrue(alpha.devices[0].certificate.commonName.contains("1111"))
        XCTAssertEqual(result.notCreated, [])
    }

    /// The file work of an import is done before the address book is
    /// touched, so it can run off the main actor.
    func testPreparingAnImportLeavesTheAddressBookAlone() throws {
        let store = KeyLibraryStore(root: work.appendingPathComponent("lib"), station: "Test")
        let plan = KeyImportPlanner.plan(folders: [try makeDistributorFolder()])
        let prepared = try KeyLibraryStore.prepare(plan, root: store.root)
        XCTAssertTrue(store.library.sites.isEmpty)
        XCTAssertEqual(prepared.sites.reduce(0) { $0 + $1.certificates.devices.count }, 4)

        let result = try store.importPrepared(prepared)
        XCTAssertEqual(result.sites.map(\.name), ["Distributor", "CXB", "Gridlab"])
        XCTAssertEqual(store.revision, 1, "one change to the address book for the whole import")
    }

    func testAPlainImportIsClassifiedUnlessTheKindIsGiven() throws {
        let store = KeyLibraryStore(root: work.appendingPathComponent("lib"), station: "Test")
        let lab = work.appendingPathComponent("Lab", isDirectory: true)
        try writeCertificate(cn: "MDA MDI SM.Clipster.100000001", into: lab.appendingPathComponent("Clipster"))
        let cinema = work.appendingPathComponent("Prisma", isDirectory: true)
        try writeCertificate(cn: "OBAE SM.Dolby-CAT1710-100001", into: cinema.appendingPathComponent("Salle 1"))
        let forced = work.appendingPathComponent("Forced", isDirectory: true)
        try writeCertificate(cn: "CS.kdmservice0-kdomain-arch", into: forced)

        XCTAssertEqual(try store.importSite(fromFolder: lab).site.kind, .facility)
        XCTAssertEqual(try store.importSite(fromFolder: cinema).site.kind, .cinema)
        XCTAssertEqual(try store.importSite(fromFolder: forced, kind: .cinema).site.kind, .cinema)
    }

    // MARK: Several folders at once

    /// A distributor's delivery read right and a multiplex read wrong, chosen
    /// together: correcting the second leaves the first as it was.
    func testEachChosenFolderCanBeReadItsOwnWay() {
        let distributor = KeyImportPlanner.plan(
            folder: work.appendingPathComponent("Distrib"),
            found: [.init(subfolder: "Prisma", certificate: info("SM.Barco.1")),
                    .init(subfolder: "Folio", certificate: info("SM.Barco.2"))])
        let multiplex = KeyImportPlanner.plan(
            folder: work.appendingPathComponent("Multiplex"),
            found: [.init(subfolder: "Bleu", certificate: info("SM.Barco.3")),
                    .init(subfolder: "Rouge", certificate: info("SM.Barco.4"))])
        var plan = KeyImportPlan(sources: [distributor, multiplex])
        XCTAssertEqual(plan.splittableSources.count, 2)
        XCTAssertEqual(plan.sources.map(\.grouping), [.perSubfolder, .perSubfolder])

        plan.setGrouping(.single, for: multiplex.folder)

        XCTAssertEqual(plan.sources.map(\.grouping), [.perSubfolder, .single])
        XCTAssertEqual(plan.sites.map(\.name), ["Folio", "Prisma", "Multiplex"])
    }
}
