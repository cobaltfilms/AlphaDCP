import XCTest
import AlphaSubDCPWrite
@testable import AlphaDCPKit

/// Dolby's certificate lookup, read as data: the serial numbers a booker
/// pastes, the page's answer, and the one certificate of an archive a KDM is
/// addressed to. Nothing here goes on the network except the last test, which
/// is asked for by name.
///
/// The answer below is the page's own, as fetched on 2026-11-11, cut down to
/// one of each case it knows. The archives are built on the spot with
/// certificates made by the system's LibreSSL, under the names Dolby gives
/// its entries.
@MainActor
final class DolbyCertificatesTests: XCTestCase {

    private var work: URL!

    override func setUpWithError() throws {
        work = FileManager.default.temporaryDirectory
            .appendingPathComponent("DolbyCertificatesTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: work)
    }

    // MARK: Serial numbers

    func testSerialsAreReadHoweverTheyWerePasted() {
        XCTAssertEqual(DolbyCertificates.serials(in: "234500, 340400"), ["234500", "340400"])
        XCTAssertEqual(DolbyCertificates.serials(in: "234500\n340400;H0003100\t511500  "),
                       ["234500", "340400", "H0003100", "511500"])
        // Once each, whatever the case; what a spreadsheet drags along is dropped.
        XCTAssertEqual(DolbyCertificates.serials(in: "“234500”, 234500, h0003100, H0003100, SN: 360100-03"),
                       ["234500", "h0003100", "360100-03"])
        // A word is not a serial number.
        XCTAssertEqual(DolbyCertificates.serials(in: "Salle bleue, serial"), [])
        XCTAssertEqual(DolbyCertificates.serials(in: "   "), [])
    }

    func testTheRequestIsTheFormThePageSends() throws {
        let request = DolbyCertificates.lookupRequest(serials: ["234500", "H0003100"])
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.host, "www.dolbycustomer.com")
        XCTAssertEqual(request.url?.scheme, "https")
        XCTAssertEqual(request.url?.path, "/cinema/Certificates/GetFilesAjax")
        XCTAssertEqual(String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self),
                       "serialNumbersString=234500%2C%20H0003100")
    }

    // MARK: The page's answer

    private func link(_ dir: String, _ file: String) -> String {
        """
                        <tr>
                            <td>
                                <a onClick="gtag('event', 'page_view', { page_path: '/cinema/Certificates/download/\(file)' });" href='/cinema/Certificates/Download?id=10&amp;dir=/certificates/\(dir)&amp;file=\(file)'>
                                    <span class='glyphicon glyphicon-download-alt' aria-hidden='true'></span>
                                    \(file)
                                </a>
                            </td>
                        </tr>
        """
    }

    private let later = """
                        <tr class="warning">
                            <td>
                                The serial number you searched for was not found, but we did find a later version of the certificate that should work.
                            </td>
                        </tr>
    """

    private func block(_ serial: String, _ rows: String) -> String {
        """
            <hr />
            <h5>Certificate(s) for SN <strong>\(serial)</strong></h5>
            <table class="table table-bordered table-striped">
                <tbody>
        \(rows)
                </tbody>
            </table>
        """
    }

    private var answer: String {
        "<br />\n<h4>Results</h4>\n"
        + block("234500", link("234xxx", "Dolby-IMB-234500.dcicerts.zip"))
        + block("1500", """
                    <tr class="warning"><td>More than one certificate matching this serial number was found. <br>
                            Please choose the one corresponding to your product.</td></tr>
            """ + link("CAT745_1000_thru_1999", "cert_Dolby-CAT745-1500.zip")
                + link("DSP100_1000_thru_1999", "cert_Dolby256-DSP100-1500.zip"))
        + block("360100", """
                    <tr class="warning"><td>More than one certificate matching this serial number was found.</td></tr>
            """ + later + link("360xxx", "cert_Dolby-IMS3000-360100-03-MPEG.zip")
                + later + link("360xxx", "cert_Dolby-IMS3000-360100-03-SMPTE.zip"))
        + block("99999999", """
                <tr class="danger"><td>No certificate matching the serial number <strong>99999999</strong>.<br />
                        Click <a href="/cinema/Content/Dolby_Digital_Cinema_Serial_Number_Lookup_v2.pdf" target="_blank">How to find my media block serial number</a> and try again or <a href="#" class="show_help">Contact Us</a> for more support.</td></tr>
            """)
        + block("215100", link("215xxx", "Dolby-DCP2000-215100.certs.zip"))
    }

    func testTheAnswerIsReadSerialBySerial() throws {
        let results = try XCTUnwrap(DolbyCertificates.parse(lookup: answer))
        XCTAssertEqual(results.map(\.serial), ["234500", "1500", "360100", "99999999", "215100"])

        let imb = results[0]
        XCTAssertEqual(imb.offers.map(\.fileName), ["Dolby-IMB-234500.dcicerts.zip"])
        XCTAssertEqual(imb.offers[0].product, "IMB")
        XCTAssertEqual(imb.offers[0].flavour, .combined)
        XCTAssertFalse(imb.offers[0].isLaterVersion)
        XCTAssertEqual(imb.offers[0].url.absoluteString,
                       "https://www.dolbycustomer.com/cinema/Certificates/Download?id=10&dir=/certificates/234xxx&file=Dolby-IMB-234500.dcicerts.zip")
        XCTAssertEqual(imb.preselected, [imb.offers[0].id])

        XCTAssertEqual(results[4].offers[0].product, "DCP2000")
        XCTAssertEqual(results[4].offers[0].flavour, .combined)
    }

    /// A CAT745 and a DSP100 share a number range. Which one this is, only
    /// the person holding the unit knows: nothing is ticked for them.
    func testANumberTwoProductsShareIsLeftToTheOperator() throws {
        let shared = try XCTUnwrap(DolbyCertificates.parse(lookup: answer))[1]
        XCTAssertEqual(shared.offers.map(\.product), ["CAT745", "DSP100"])
        XCTAssertTrue(shared.isAmbiguous)
        XCTAssertEqual(shared.preselected, [])
    }

    /// An IMS3000 is offered as two archives. The page calls that "more than
    /// one certificate" too, but it is one product: the SMPTE one is ticked.
    func testOfAnSMPTEAndAnInteropArchiveTheSMPTEOneIsTicked() throws {
        let ims = try XCTUnwrap(DolbyCertificates.parse(lookup: answer))[2]
        XCTAssertEqual(ims.offers.map(\.flavour), [.interop, .smpte])
        XCTAssertEqual(ims.offers.map(\.product), ["IMS3000", "IMS3000"])
        XCTAssertFalse(ims.isAmbiguous)
        XCTAssertEqual(ims.preselected, ["360100|cert_Dolby-IMS3000-360100-03-SMPTE.zip"])
        XCTAssertEqual(ims.offers.map(\.isLaterVersion), [true, true])
        XCTAssertEqual(DolbyCertificates.certificateFileName(for: ims.offers[1]),
                       "Dolby-IMS3000-360100-03.pem")
    }

    /// The "not found" row carries links of its own — to a PDF and to "#".
    /// Neither is a certificate.
    func testASerialWithNoCertificateOffersNothing() throws {
        let missing = try XCTUnwrap(DolbyCertificates.parse(lookup: answer))[3]
        XCTAssertFalse(missing.isFound)
        XCTAssertEqual(missing.offers, [])
    }

    func testAnAnswerThatIsNotTheLookupsIsNotRead() {
        XCTAssertNil(DolbyCertificates.parse(lookup: "<html><body>Service unavailable</body></html>"))
        XCTAssertNil(DolbyCertificates.parse(lookup: ""))
    }

    /// The answer is remote text. Only this site's own download address is
    /// ever followed, and only for a bare file name.
    func testALinkToAnywhereElseIsNotFollowed() throws {
        func offers(_ href: String) throws -> [DolbyCertificates.Offer] {
            let html = block("1", "<tr><td><a href='\(href)'>x</a></td></tr>")
            return try XCTUnwrap(DolbyCertificates.parse(lookup: html))[0].offers
        }
        XCTAssertEqual(try offers("https://example.com/cinema/Certificates/Download?id=10&amp;file=a.zip"), [])
        XCTAssertEqual(try offers("http://www.dolbycustomer.com/cinema/Certificates/Download?id=10&amp;file=a.zip"), [])
        XCTAssertEqual(try offers("//example.com/cinema/Certificates/Download?file=a.zip"), [])
        XCTAssertEqual(try offers("/cinema/Other/Download?id=10&amp;file=a.zip"), [])
        XCTAssertEqual(try offers("/cinema/Certificates/Download?id=10&amp;file=../../etc/passwd"), [])
        XCTAssertEqual(try offers("/cinema/Certificates/Download?id=10&amp;file=dir/a.zip"), [])
        XCTAssertEqual(try offers("javascript:alert(1)"), [])
        XCTAssertEqual(try offers("/cinema/Certificates/Download?id=10&amp;dir=/certificates/1xxx&amp;file=a.zip").count, 1)
    }

    // MARK: Which entry of an archive

    func testTheKDMCertificateIsFoundInEveryArchiveDolbyServes() {
        // The listings of the archives fetched on 2026-11-11.
        XCTAssertEqual(DolbyCertificates.leafEntry(among: [
            "Dolby-IMS2000-340400.cert.mpeg.pem", "Dolby-IMS2000-340400.cert.sha256.pem",
            "Dolby-IMS2000-340400.cert.sha256_sign.pem", "Dolby-IMS2000-340400.cert.sms.pem",
            "Dolby-IMS2000-340400.chain.mpeg.pem", "Dolby-IMS2000-340400.chain.sha256.pem",
            "Dolby-IMS2000-340400.chain.sha256_sign.pem", "Dolby-IMS2000-340400.chain.sms.pem",
        ]), "Dolby-IMS2000-340400.cert.sha256.pem")
        XCTAssertEqual(DolbyCertificates.leafEntry(among: [
            "Dolby-DCP2000-215100.cert.mpeg.pem", "Dolby-DCP2000-215100.cert.sha1.pem",
            "Dolby-DCP2000-215100.cert.sha256.pem", "Dolby-DCP2000-215100.chain.mpeg.pem",
            "Dolby-DCP2000-215100.chain.sha1.pem", "Dolby-DCP2000-215100.chain.sha256.pem",
        ]), "Dolby-DCP2000-215100.cert.sha256.pem")
        XCTAssertEqual(DolbyCertificates.leafEntry(among: [
            "cert_Dolby-IMS3000-360100-03-SMPTE.der.crt", "cert_Dolby-IMS3000-360100-03-SMPTE.pem.crt",
            "cert_Dolby-IMS3000-360100-03-SMPTE.pem", "cert_chain_Dolby-IMS3000-360100-03-SMPTE.pem",
        ]), "cert_Dolby-IMS3000-360100-03-SMPTE.pem.crt")
        // A DSP100 archive has no plain .pem at all.
        XCTAssertEqual(DolbyCertificates.leafEntry(among: [
            "cert_Dolby256-DSP100-1500.der.crt", "cert_Dolby256-DSP100-1500.pem.crt",
            "cert_chain_Dolby256-DSP100-1500.pem",
        ]), "cert_Dolby256-DSP100-1500.pem.crt")
    }

    /// The oldest DCP2000 archives predate the SMPTE certificate.
    func testAnArchiveWithoutASHA256CertificateGivesItsSHA1One() {
        XCTAssertEqual(DolbyCertificates.leafEntry(among: [
            "Dolby-DCP2000-200100.cert.mpeg.pem", "Dolby-DCP2000-200100.cert.sha1.pem",
            "Dolby-DCP2000-200100.chain.mpeg.pem", "Dolby-DCP2000-200100.chain.sha1.pem",
        ]), "Dolby-DCP2000-200100.cert.sha1.pem")
    }

    func testAChainOrAManagementCertificateIsNeverTheTarget() {
        XCTAssertNil(DolbyCertificates.leafEntry(among: [
            "Dolby-IMB-1.cert.sms.pem", "Dolby-IMB-1.cert.mpeg.pem", "Dolby-IMB-1.chain.sha256.pem",
            "cert_chain_Dolby-CAT745-1.pem", "readme.txt",
        ]))
        // An entry with a path in its name is not read, whatever it is called.
        XCTAssertNil(DolbyCertificates.leafEntry(among: ["../Dolby-IMB-1.cert.sha256.pem",
                                                         "a/Dolby-IMB-1.cert.sha256.pem"]))
    }

    // MARK: Reading a download

    @discardableResult
    private func run(_ tool: String, _ args: [String]) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.currentDirectoryURL = work
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }

    /// A root and a leaf it signed; the leaf's common name is `cn`.
    private func makeChain(_ name: String, cn: String) throws -> (leaf: URL, root: URL) {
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
        XCTAssertEqual(try run("/usr/bin/openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-keyout", rootKey, "-out", rootPEM, "-days", "3650",
            "-subj", "/O=DC4.SMPTE.TEST/CN=.root.\(name)"]), 0)
        XCTAssertEqual(try run("/usr/bin/openssl", ["x509", "-in", rootPEM, "-signkey", rootKey,
            "-out", rootPEM, "-days", "3650", "-extfile", ext.path, "-extensions", "ca"]), 0)
        XCTAssertEqual(try run("/usr/bin/openssl", ["req", "-new", "-newkey", "rsa:2048", "-nodes",
            "-keyout", leafKey, "-out", leafCSR, "-subj", "/O=DC4.SMPTE.TEST/CN=\(cn)"]), 0)
        XCTAssertEqual(try run("/usr/bin/openssl", ["x509", "-req", "-in", leafCSR, "-CA", rootPEM,
            "-CAkey", rootKey, "-CAcreateserial", "-out", leafPEM, "-days", "365",
            "-extfile", ext.path, "-extensions", "leaf"]), 0)
        return (work.appendingPathComponent(leafPEM), work.appendingPathComponent(rootPEM))
    }

    /// An archive holding `entries` (name → file to copy in).
    private func zip(_ name: String, _ entries: [(String, URL)]) throws -> Data {
        let dir = work.appendingPathComponent("zip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (entry, source) in entries {
            try FileManager.default.copyItem(at: source, to: dir.appendingPathComponent(entry))
        }
        let archive = work.appendingPathComponent(name)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        p.arguments = ["-q", "-j", archive.path] + entries.map { dir.appendingPathComponent($0.0).path }
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        return try Data(contentsOf: archive)
    }

    private func commonName(ofPEM data: Data) throws -> String {
        let cert = try XCTUnwrap(CertificateInfo.certificates(in: data).first)
        return CertificateInfo.inspect(cert).commonName
    }

    /// A Doremi-line archive: of its certificates, the SMPTE security
    /// manager's is the one that comes out.
    func testTheSMPTECertificateComesOutOfAnArchiveOfSeveral() throws {
        let smpte = try makeChain("smpte", cn: "LE SPB MD FM SM.IMB-234500.DC.DOLPHIN.DC4.SMPTE")
        let mpeg = try makeChain("mpeg", cn: "LE SPB MD FM SM.IMB_MPEG-234500.MXFi.DOLPHIN.DC4.INTEROP")
        let sms = try makeChain("sms", cn: "SMS.IMB-234500.SMS.DOLPHIN.DC4.SMPTE")
        let chain = work.appendingPathComponent("chain.pem")
        try (String(contentsOf: smpte.leaf, encoding: .utf8) + String(contentsOf: smpte.root, encoding: .utf8))
            .write(to: chain, atomically: true, encoding: .utf8)
        let data = try zip("Dolby-IMB-234500.dcicerts.zip", [
            ("Dolby-IMB-234500.cert.mpeg.pem", mpeg.leaf),
            ("Dolby-IMB-234500.cert.sha256.pem", smpte.leaf),
            ("Dolby-IMB-234500.cert.sms.pem", sms.leaf),
            ("Dolby-IMB-234500.chain.sha256.pem", chain),
        ])
        let pem = try DolbyCertificates.leaf(inDownload: data, named: "Dolby-IMB-234500.dcicerts.zip")
        XCTAssertEqual(try commonName(ofPEM: pem), "LE SPB MD FM SM.IMB-234500.DC.DOLPHIN.DC4.SMPTE")
    }

    /// The page also serves a certificate on its own.
    func testALooseCertificateIsTakenAsItIs() throws {
        let leaf = try makeChain("loose", cn: "SM.Dolby256-DSP100-000005dc").leaf
        let pem = try DolbyCertificates.leaf(inDownload: Data(contentsOf: leaf),
                                             named: "cert_Dolby256-DSP100-1500.pem.crt")
        XCTAssertEqual(try commonName(ofPEM: pem), "SM.Dolby256-DSP100-000005dc")
    }

    func testWhatIsNotACertificateIsRefusedWithItsName() throws {
        XCTAssertThrowsError(try DolbyCertificates.leaf(inDownload: Data("<html>Not Found</html>".utf8),
                                                        named: "a.zip")) {
            XCTAssertEqual($0 as? DolbyCertificates.LookupError, .notAnArchive("a.zip"))
        }
        // An archive whose only certificate is an authority's: a KDM to it
        // unlocks nothing.
        let root = try makeChain("ca", cn: "SM.X").root
        let onlyCA = try zip("ca.zip", [("cert_Dolby-CAT745-1.pem.crt", root)])
        XCTAssertThrowsError(try DolbyCertificates.leaf(inDownload: onlyCA, named: "ca.zip")) {
            XCTAssertEqual($0 as? DolbyCertificates.LookupError, .noCertificate("ca.zip"))
        }
        // An archive with nothing a KDM is addressed to.
        let sms = try makeChain("s", cn: "SMS.IMB-1").leaf
        let onlySMS = try zip("sms.zip", [("Dolby-IMB-1.cert.sms.pem", sms)])
        XCTAssertThrowsError(try DolbyCertificates.leaf(inDownload: onlySMS, named: "sms.zip")) {
            XCTAssertEqual($0 as? DolbyCertificates.LookupError, .noCertificate("sms.zip"))
        }
        XCTAssertThrowsError(try DolbyCertificates.leaf(
            inDownload: Data(count: DolbyCertificates.maxDownloadBytes + 1), named: "big.zip")) {
            XCTAssertEqual($0 as? DolbyCertificates.LookupError, .tooLarge("big.zip"))
        }
    }

    // MARK: End to end, without the network

    private func response(_ url: URL, _ status: Int = 200) -> URLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    func testALookupAndAFetchPutAScreenInTheAddressBook() async throws {
        let leaf = try makeChain("e2e", cn: "LE SPB MD FM SM.IMB-234500.DC.DOLPHIN.DC4.SMPTE").leaf
        let archive = try zip("Dolby-IMB-234500.dcicerts.zip",
                              [("Dolby-IMB-234500.cert.sha256.pem", leaf)])
        let html = "<h4>Results</h4>" + block("234500", link("234xxx", "Dolby-IMB-234500.dcicerts.zip"))
            + block("99999999", "<tr class=\"danger\"><td>No certificate matching the serial number</td></tr>")
        let transport: DolbyCertificates.Transport = { request in
            let url = request.url!
            if request.httpMethod == "POST" {
                return (Data(html.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            return (archive, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        let results = try await DolbyCertificates.lookup(serials: ["234500", "99999999"], transport: transport)
        XCTAssertEqual(results.map(\.isFound), [true, false])
        let fetched = await DolbyCertificates.fetch(results.flatMap(\.offers),
                                                    into: work.appendingPathComponent("fetched"),
                                                    transport: transport)
        XCTAssertEqual(fetched.count, 1)
        let file = try fetched[0].result.get()
        XCTAssertEqual(file.lastPathComponent, "Dolby-IMB-234500.pem")

        let store = KeyLibraryStore(root: work.appendingPathComponent("lib"), station: "Station A")
        let site = KeySite(name: "Prisma")
        try store.upsert(site)
        let report = try store.addCertificates([file], to: site.id)
        XCTAssertEqual(report.added, ["Dolby-IMB-234500"])
        let device = try XCTUnwrap(store.library.site(id: site.id)?.devices.first)
        XCTAssertEqual(device.certificate.commonName, "LE SPB MD FM SM.IMB-234500.DC.DOLPHIN.DC4.SMPTE")
    }

    func testAServerErrorAndAnEmptyListAreSaid() async {
        let failing: DolbyCertificates.Transport = { request in
            (Data(), HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!)
        }
        do {
            _ = try await DolbyCertificates.lookup(serials: ["1"], transport: failing)
            XCTFail("a 503 is not an answer")
        } catch {
            XCTAssertEqual(error as? DolbyCertificates.LookupError, .server(503))
        }
        do {
            _ = try await DolbyCertificates.lookup(serials: [], transport: failing)
            XCTFail("nothing to look up")
        } catch {
            XCTAssertEqual(error as? DolbyCertificates.LookupError, .noSerials)
        }
        do {
            _ = try await DolbyCertificates.lookup(
                serials: (0...DolbyCertificates.maxSerials).map { "\(100000 + $0)" }, transport: failing)
            XCTFail("too many")
        } catch {
            XCTAssertEqual(error as? DolbyCertificates.LookupError,
                           .tooManySerials(DolbyCertificates.maxSerials + 1))
        }
        // One failed download does not stop the others, and says which.
        let offer = DolbyCertificates.Offer(
            serial: "1", fileName: "a.zip",
            url: URL(string: "https://www.dolbycustomer.com/cinema/Certificates/Download?id=10&file=a.zip")!,
            product: "IMB", flavour: .combined)
        let fetched = await DolbyCertificates.fetch([offer], into: work.appendingPathComponent("f"),
                                                    transport: failing)
        XCTAssertEqual(fetched.count, 1)
        XCTAssertThrowsError(try fetched[0].result.get()) {
            XCTAssertEqual($0 as? DolbyCertificates.LookupError, .server(503))
        }
    }

    // MARK: The real site, on demand
    //
    // ALPHADCP_DOLBY_LIVE=<serial numbers, comma-separated>
    //
    // Sends one lookup to dolbycustomer.com and fetches what is ticked by
    // default — the check that the page still answers in the form read above.

    func testTheRealSiteStillAnswersInTheFormWeRead() async throws {
        guard let wanted = ProcessInfo.processInfo.environment["ALPHADCP_DOLBY_LIVE"] else {
            throw XCTSkip("set ALPHADCP_DOLBY_LIVE to serial numbers to ask the real site")
        }
        let serials = DolbyCertificates.serials(in: wanted)
        let results = try await DolbyCertificates.lookup(serials: serials)
        XCTAssertEqual(results.map(\.serial), serials)
        for result in results {
            print("SN \(result.serial): \(result.offers.map { "\($0.fileName) [\($0.product) \($0.flavour.rawValue)\($0.isLaterVersion ? " later" : "")]" }) ambiguous=\(result.isAmbiguous)")
        }
        let offers = results.flatMap { r in r.offers.filter { r.preselected.contains($0.id) } }
        let fetched = await DolbyCertificates.fetch(offers, into: work.appendingPathComponent("live"))
        for item in fetched {
            let file = try item.result.get()
            let info = try XCTUnwrap(CertificateInfo.read(file))
            print("  \(file.lastPathComponent): \(info.commonName) — O=\(info.organization ?? "")")
            XCTAssertFalse(info.isCertificateAuthority)
        }
    }
}
