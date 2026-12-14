import XCTest
@testable import AlphaDCPKit

/// Cinema or lab, from the certificate alone. The CommonNames are real shapes
/// from distributors' CERTS folders: what a booth's server, a projector, a
/// mastering station and a KDM-issuing system each call themselves.
final class CertificateClassifierTests: XCTestCase {

    private func cert(_ cn: String, organization: String? = nil, ca: Bool = false) -> CertificateInfo {
        CertificateInfo(commonName: cn, organization: organization,
                        thumbprint: UUID().uuidString, isCertificateAuthority: ca)
    }

    private func device(_ cn: String) -> KeyDevice {
        KeyDevice(name: cn, certificateFile: "\(cn).pem", originalFilename: "\(cn).pem",
                  certificate: cert(cn))
    }

    // MARK: One certificate

    func testPlaybackDevicesAreCinemas() {
        for cn in ["SM PR.Barco-ICMP.0000000001",
                   "LE SPB MD FM SM.DCP2000-…",
                   "SMS.NP4000-240001.HTTPS.AUTOGEN.SMPTE",
                   "OBAE SM.Dolby-CAT1710-100001",
                   "SM.Sony.XCT-M10.2200001"] {
            XCTAssertEqual(CertificateClassifier.classify(cert(cn))?.kind, .cinema, cn)
        }
    }

    func testContentSignersAndMasteringSystemsAreLabs() {
        for cn in ["MDA MDI SM.Clipster.100000001",
                   "CS.gridlab.smpte-430-2.LEAF",
                   "CS.kdmservice0-kdomain-arch"] {
            XCTAssertEqual(CertificateClassifier.classify(cert(cn))?.kind, .facility, cn)
        }
    }

    /// A Clipster carries the playback roles too — it plays back what it
    /// masters — and is still a lab's machine.
    func testAMasteringSystemWinsOverItsPlaybackRoles() throws {
        let verdict = try XCTUnwrap(CertificateClassifier.classify(cert("MDA MDI SM.Clipster.100000001")))
        XCTAssertEqual(verdict.kind, .facility)
        XCTAssertTrue(verdict.reason.contains("Clipster"), verdict.reason)
    }

    func testTheReasonSaysWhatDecided() throws {
        let signer = try XCTUnwrap(CertificateClassifier.classify(cert("CS.gridlab.smpte-430-2.LEAF")))
        XCTAssertEqual(signer.reason, "content-signer certificate (a KDM-issuing system)")
        let booth = try XCTUnwrap(CertificateClassifier.classify(cert("SM PR.Barco-ICMP.0000000001")))
        XCTAssertTrue(booth.reason.contains("SM PR"), booth.reason)
    }

    func testRolesAreReadCaseInsensitively() {
        XCTAssertEqual(CertificateClassifier.classify(cert("cs.some-issuer"))?.kind, .facility)
        XCTAssertEqual(CertificateClassifier.classify(cert("sm.unknown-make.123"))?.kind, .cinema)
    }

    /// The make alone is enough when the manufacturer left the roles out —
    /// in the CN or in the Organization.
    func testTheMakeDecidesWithoutRoles() {
        XCTAssertEqual(CertificateClassifier.classify(cert("Christie IMB 4402"))?.kind, .cinema)
        XCTAssertEqual(CertificateClassifier.classify(
            cert("Mastering 2", organization: "Fraunhofer IIS"))?.kind, .facility)
        XCTAssertEqual(CertificateClassifier.classify(cert("easyDCP KDM Creator"))?.kind, .facility)
    }

    /// Short makes are whole words: "nec" inside a serial is not NEC.
    func testShortNamesMustStandAlone() {
        XCTAssertNil(CertificateClassifier.classify(cert("Connecticut workstation")))
        XCTAssertEqual(CertificateClassifier.classify(cert("NEC NC1200C"))?.kind, .cinema)
    }

    func testACertificateAuthorityIsNotARecipient() {
        XCTAssertNil(CertificateClassifier.classify(cert("SM PR.Barco-ICMP.0000000001", ca: true)))
        XCTAssertNil(CertificateClassifier.classify(cert("CS.gridlab.smpte-430-2.LEAF", ca: true)))
    }

    func testANameThatSaysNothingGetsNoVerdict() {
        XCTAssertNil(CertificateClassifier.classify(cert("Projector 1")))
        XCTAssertNil(CertificateClassifier.classify(cert(".root.Prisma")))
    }

    // MARK: A whole site

    func testOneLabMachineMakesTheSiteALab() {
        let devices = [device("SM PR.Barco-ICMP.0000000001"), device("MDA MDI SM.Clipster.100000001")]
        XCTAssertEqual(CertificateClassifier.classify(devices: devices)?.kind, .facility)
    }

    func testPlaybackOnlyIsACinema() {
        let devices = [device("Projector 1"), device("SM.Sony.XCT-M10.2200001")]
        let verdict = CertificateClassifier.classify(devices: devices)
        XCTAssertEqual(verdict?.kind, .cinema)
    }

    func testNothingRecognisableIsNoVerdict() {
        XCTAssertNil(CertificateClassifier.classify(devices: []))
        XCTAssertNil(CertificateClassifier.classify(devices: [device("Projector 1")]))
    }
}
