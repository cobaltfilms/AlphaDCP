import XCTest
@testable import AlphaDCPKit

/// Whether a DKDM listed in a (shared) library is addressed to the signer
/// installed on this station. Synthetic subjects throughout, plus one
/// throwaway OpenSSL leaf to check the dnQualifier is computed the way ST
/// 430-2 defines it. The real signer store is never read.
final class SignerMatchTests: XCTestCase {

    private let ours = SignerIdentity(commonName: "CS.station.leaf", dnQualifier: "ab+cd/ef,gh=")

    // MARK: dnQualifier first

    func testTheSameDNQualifierIsThisSigner() {
        let subject = #"dnQualifier=ab\+cd/ef\,gh=,CN=CS.station.leaf,OU=Mastering,O=Test Facility"#
        XCTAssertEqual(ours.match(recipientSubject: subject), .thisSigner)
    }

    func testTheDNQualifierDecidesEvenWhenTheNameAgrees() {
        // Another key pair under the same CommonName: a regenerated signer.
        let subject = #"dnQualifier=zz\+yy/xx=,CN=CS.station.leaf,O=Test Facility"#
        XCTAssertEqual(ours.match(recipientSubject: subject), .anotherSigner)
    }

    func testAReissuedCertificateAroundTheSameKeyStillMatches() {
        let subject = #"O=Test Facility,CN=CS.station.leaf.2037,dnQualifier=ab\+cd/ef\,gh="#
        XCTAssertEqual(ours.match(recipientSubject: subject), .thisSigner)
    }

    func testHexEscapesAndOIDSpellingsAreRead() {
        XCTAssertEqual(ours.match(recipientSubject: #"2.5.4.46=ab\2Bcd/ef\2Cgh=,2.5.4.3=other"#), .thisSigner)
        XCTAssertEqual(ours.match(recipientSubject: #"OID.2.5.4.46=ab\+cd/ef\,gh="#), .thisSigner)
        XCTAssertEqual(ours.match(recipientSubject: #"DNQUALIFIER = ab\+cd/ef\,gh= , CN=x"#), .thisSigner)
    }

    func testAMultiValuedRDNIsSplitOnItsUnescapedPlus() {
        let subject = #"CN=someone+dnQualifier=ab\+cd/ef\,gh=,O=Test Facility"#
        XCTAssertEqual(ours.match(recipientSubject: subject), .thisSigner)
    }

    /// Some tools write a base64 dnQualifier's `+` unescaped. The parser,
    /// splitting on commas only, opens such a DKDM; so must the match.
    func testAnUnescapedPlusInTheDNQualifierStillMatches() {
        let key = SignerIdentity(commonName: "CS.station.leaf", dnQualifier: "AAAAAAAA+BBBBBBBBB+CCCCCC+Q=")
        let subject = "dnQualifier=AAAAAAAA+BBBBBBBBB+CCCCCC+Q=,CN=CS.station.leaf,O=Facility"
        XCTAssertEqual(key.match(recipientSubject: subject), .thisSigner)
        XCTAssertEqual(key.match(recipientSubject: "dnQualifier=BAAAAAAA+BBBBBBBBB+CCCCCC+Q=,CN=CS.station.leaf"),
                       .anotherSigner)
    }

    // MARK: CommonName as the fallback

    func testWithoutADNQualifierTheCommonNameDecides() {
        XCTAssertEqual(ours.match(recipientSubject: "CN=CS.station.leaf,O=Test Facility"), .thisSigner)
        XCTAssertEqual(ours.match(recipientSubject: "CN=SM.other.leaf,O=Another Facility"), .anotherSigner)
    }

    func testAnIdentityWithoutADNQualifierFallsBackToTheName() {
        let nameOnly = SignerIdentity(commonName: "CS.station.leaf", dnQualifier: nil)
        XCTAssertEqual(nameOnly.match(recipientSubject: "dnQualifier=xyz=,CN=CS.station.leaf"), .thisSigner)
        XCTAssertEqual(nameOnly.match(recipientSubject: "dnQualifier=xyz=,CN=CS.other"), .anotherSigner)
    }

    func testNothingComparableIsUnknown() {
        XCTAssertEqual(ours.match(recipientSubject: "—"), .unknown)
        XCTAssertEqual(ours.match(recipientSubject: ""), .unknown)
        XCTAssertEqual(ours.match(recipientSubject: "O=Test Facility"), .unknown)
        XCTAssertEqual(SignerIdentity(commonName: nil, dnQualifier: nil)
            .match(recipientSubject: "CN=x,dnQualifier=y="), .unknown)
    }

    // MARK: On a received DKDM

    func testADKDMWithNoSignerInstalledIsUnknown() {
        let dkdm = ReceivedDKDM(file: "a.xml", originalFilename: "a.xml", contentTitle: "Film",
                                cplID: UUID(), notBefore: Date(), notAfter: Date().addingTimeInterval(86_400),
                                keyCount: 1, recipientSubject: "dnQualifier=xyz=,CN=CS.other",
                                contentHash: "h")
        XCTAssertEqual(dkdm.recipientMatch(nil), .unknown)
        XCTAssertEqual(dkdm.recipientMatch(ours), .anotherSigner)
    }

    // MARK: From a certificate

    func testTheLeafDNQualifierIsTheSHA1OfItsPublicKey() throws {
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("SignerMatchTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        XCTAssertEqual(try run("/usr/bin/openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes",
                                                    "-keyout", "leaf.key", "-out", "leaf.pem", "-days", "30",
                                                    "-subj", "/O=Test Facility/CN=CS.test.leaf"], in: work).status, 0)
        // ST 430-2: base64(SHA-1(DER PKCS#1 RSAPublicKey)), computed by
        // OpenSSL independently of Security.framework.
        let expected = try run("/bin/sh", ["-c", "/usr/bin/openssl rsa -in leaf.key -RSAPublicKey_out -outform DER 2>/dev/null | /usr/bin/openssl sha1 -binary | /usr/bin/base64"], in: work)
            .output.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse(expected.isEmpty)

        let identity = try XCTUnwrap(SignerIdentity.installed(inSignerDirectory: work))
        XCTAssertEqual(identity.commonName, "CS.test.leaf")
        XCTAssertEqual(identity.dnQualifier, expected)

        let escaped = expected.replacingOccurrences(of: "+", with: "\\+")
        XCTAssertEqual(identity.match(recipientSubject: "dnQualifier=\(escaped),CN=CS.test.leaf,O=Test Facility"),
                       .thisSigner)
        XCTAssertNil(SignerIdentity.installed(inSignerDirectory: work.appendingPathComponent("none")))
    }

    private func run(_ tool: String, _ args: [String], in dir: URL) throws -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.currentDirectoryURL = dir
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
