import XCTest
import ASDCPBridge
@testable import AlphaDCPValidation

/// CPL signatures and signer chains. The fixture is real: a chain generated
/// by the same bridge AlphaDCP signs with, and a CPL signed by it — so a
/// regression in either the signer or the verifier shows here.
final class SignatureRulesTests: XCTestCase {

    static var dir: URL!
    static var signedCPL: Data!

    override class func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sigtest-\(UUID())")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var err = [CChar](repeating: 0, count: 512)
        guard asdcpb_generate_signer_chain(dir.path, "Test Lab", &err, 512) == 0 else { return }
        let cpl = dir.appendingPathComponent("CPL.xml")
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <CompositionPlaylist xmlns="http://www.smpte-ra.org/schemas/429-7/2006/CPL">
          <Id>urn:uuid:\(UUID().uuidString.lowercased())</Id>
          <IssueDate>\(ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: "Z", with: "+00:00"))</IssueDate>
          <ContentTitleText>SIG_TEST</ContentTitleText>
          <ReelList/>
        </CompositionPlaylist>
        """
        try? Data(xml.utf8).write(to: cpl)
        let f = { (n: String) in dir.appendingPathComponent(n).path }
        guard asdcpb_sign_xml(cpl.path, f("leaf.key"), f("leaf.pem"), f("intermediate.pem"), f("root.pem"),
                              cpl.path, &err, 512) == 0 else { return }
        signedCPL = try? Data(contentsOf: cpl)
    }

    override class func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    /// The signed CPL, optionally edited, verified.
    func fact(_ edit: (String) -> String = { $0 }) throws -> PackageContext.SignatureFact {
        let data = try XCTUnwrap(Self.signedCPL, "the bridge could not sign the fixture")
        let url = Self.dir.appendingPathComponent("edited-\(UUID()).xml")
        try Data(edit(String(decoding: data, as: UTF8.self)).utf8).write(to: url)
        var f = SignatureVerifier.read(url, kind: .cpl, root: Self.dir, isSMPTE: true)
        f.issueDate = Date()
        return f
    }

    func findings(_ f: PackageContext.SignatureFact) -> [Finding] {
        let root = Self.dir!
        var ctx = PackageContext(package: DiscoveredPackage(rootURL: root, assetMapURL: root.appendingPathComponent("ASSETMAP"), pklURLs: [], cplURLs: []))
        ctx.signatureFacts = [f]
        return RuleRegistry.signatures.filter { $0.applies(to: ctx) }.flatMap { $0.check(ctx) }
    }

    func ids(_ f: PackageContext.SignatureFact) -> Set<String> { Set(findings(f).map(\.ruleID)) }

    // MARK: Our own signer

    func testAFreshAlphaDCPSignaturePassesEverything() throws {
        let f = try fact()
        XCTAssertEqual(f.digestMatches, true)
        XCTAssertEqual(f.signatureVerifies, true)
        XCTAssertEqual(f.certificates.count, 3)
        // Not even a warning: our own chain is the one we can make perfect.
        let all = findings(f)
        XCTAssertTrue(all.isEmpty, all.map { "\($0.ruleID): \($0.message)" }.joined(separator: "\n"))
    }

    func testTheChainIsWhatST4302Asks() throws {
        let certs = try fact().certificates
        for c in certs {
            XCTAssertEqual(c.version, 3)
            XCTAssertEqual(c.rsaModulusBits, 2048)
            XCTAssertEqual(c.rsaExponent, 65537)
            XCTAssertEqual(c.subject.dnQualifier, c.publicKeyThumbprint)
            XCTAssertNotNil(c.authorityCertIssuer, "rule 14: the lookup a Doremi does")
            XCTAssertNotNil(c.authorityCertSerial)
        }
        XCTAssertEqual(ChainAnalysis.ordered(certs)?.count, 3)
    }

    // MARK: Tampering

    func testAnEditedDocumentFailsTheDigest() throws {
        let f = try fact { $0.replacingOccurrences(of: "SIG_TEST", with: "SIG_TEST2") }
        XCTAssertEqual(f.digestMatches, false)
        XCTAssertTrue(ids(f).contains("ST429-SIGNATURE-DIGEST"))
    }

    func testAnEditedSignedInfoFailsTheValue() throws {
        // Change the recorded digest: SignedInfo no longer matches its signature.
        let f = try fact { xml in
            guard let r = xml.range(of: "DigestValue>") else { return xml }
            var s = xml
            let i = s.index(r.upperBound, offsetBy: 2)
            s.replaceSubrange(i ... i, with: s[i] == "A" ? "B" : "A")
            return s
        }
        XCTAssertEqual(f.signatureVerifies, false)
        XCTAssertTrue(ids(f).contains("ST429-SIGNATURE-VALUE"))
    }

    func testSignerWithoutSignature() throws {
        let f = try fact { xml in
            guard let a = xml.range(of: "<ds:Signature") ?? xml.range(of: "<dsig:Signature"),
                  let b = xml.range(of: "Signature>", options: .backwards) else { return xml }
            var s = xml
            s.removeSubrange(a.lowerBound ..< b.upperBound)
            return s
        }
        XCTAssertTrue(f.signerPresent)
        XCTAssertFalse(f.signaturePresent)
        XCTAssertTrue(ids(f).contains("ST429-SIGNER-SIGNATURE"))
    }

    func testAMissingIntermediateBreaksTheChain() throws {
        var f = try fact()
        f.keyInfo.remove(at: 1)
        let found = ids(f)
        XCTAssertTrue(found.contains("ST430-2-CERTIFICATE-ISSUER-MISSING"), "\(found)")
    }

    func testValidityAtSigning() throws {
        var f = try fact()
        f.issueDate = Date(timeIntervalSince1970: 0)
        XCTAssertTrue(ids(f).contains("ST430-2-CHAIN-VALID-AT-SIGNING"))
    }

    func testAFreshChainEndsBefore2038() throws {
        let f = try fact()
        XCTAssertFalse(ids(f).contains("ST430-2-CERTIFICATE-TIME-2038"))
    }

    func testACertificatePast2038IsWarned() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = dir.appendingPathComponent("c.der")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        p.arguments = ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "9000",
                       "-subj", "/CN=long", "-keyout", dir.appendingPathComponent("k.pem").path,
                       "-outform", "DER", "-out", out.path]
        p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        let cert = try X509Certificate(der: [UInt8](Data(contentsOf: out)))
        let issue = SignatureRules.certificateIssues(cert, in: [cert]).first { $0.key == "TIME-2038" }
        XCTAssertEqual(issue?.severity, .warning)
    }

    // MARK: Parsing

    func testDERIsStrict() {
        // A SEQUENCE with a long-form length for a 3-byte value: BER, not DER.
        let ber: [UInt8] = [0x30, 0x81, 0x03, 0x02, 0x01, 0x00]
        XCTAssertThrowsError(try X509Certificate(der: ber))
    }

    func testIssuerNameMatchingHandlesEscapes() throws {
        let c = try XCTUnwrap(try fact().certificates.first)
        var written = c.issuer.attributes.map { a -> String in
            let t = X509Certificate.OID.shortName(a.oid)
            return "\(t)=\(a.value.replacingOccurrences(of: "+", with: "\\+"))"
        }
        written.reverse()
        XCTAssertTrue(DistinguishedName.matches(written.joined(separator: ","), c.issuer))
    }

    /// `ALPHADCP_TEST_SIGNED_DCP=/path/a:/path/b` — packages whose CPL and PKL
    /// are signed and accepted by easyDCP/servers; every signature must verify.
    func testRealSignaturesVerify() throws {
        guard let paths = ProcessInfo.processInfo.environment["ALPHADCP_TEST_SIGNED_DCP"] else {
            throw XCTSkip("Set ALPHADCP_TEST_SIGNED_DCP to one or more signed DCP folders (colon-separated).")
        }
        for path in paths.split(separator: ":") {
            guard let ctx = PackageContextBuilder.build(at: URL(fileURLWithPath: String(path)),
                                                        options: .quick).first else {
                XCTFail("no package at \(path)")
                continue
            }
            for f in ctx.signatureFacts {
                print("SIG \(f.kind.rawValue) \(f.relativePath): signed=\(f.isSigned) digest=\(String(describing: f.digestMatches)) value=\(String(describing: f.signatureVerifies)) certs=\(f.certificates.count) err=\(f.verifyError ?? "-")")
                for c in f.certificates {
                    print("    \(c.subject.display) | issuer \(c.issuer.display) | ca=\(String(describing: c.isCA)) path=\(String(describing: c.pathLenConstraint)) ku=\(c.keyUsage.map { Array($0).sorted() } ?? []) bits=\(c.rsaModulusBits ?? 0) dnq-ok=\(c.subject.dnQualifier == c.publicKeyThumbprint) \(c.notBefore)…\(c.notAfter)")
                }
                if f.isSigned {
                    XCTAssertEqual(f.digestMatches, true, f.relativePath)
                    XCTAssertEqual(f.signatureVerifies, true, f.relativePath)
                }
            }
            let report = ValidationEngine.run(ctx, rules: RuleRegistry.signatures)
            for row in report.outcomes {
                print("[\(row.status.rawValue)] \(row.rule)")
                for f in row.findings { print("    \(f.severity.rawValue) \(f.ruleID): \(f.message) — \(f.detail ?? "")") }
            }
            XCTAssertEqual(report.outcomes.flatMap(\.findings).filter { $0.severity == .error }.map(\.message), [])
        }
    }
}
