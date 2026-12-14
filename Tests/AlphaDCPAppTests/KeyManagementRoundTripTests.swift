import XCTest
import AlphaSubDCPRead
import AlphaSubDCPWrite
@testable import AlphaDCPApp
@testable import AlphaDCPKit

/// The whole DKDM loop through the address book, with this Mac's own signer:
/// keep our certificate as a facility, issue a DKDM to it, keep that DKDM as
/// received, and get the same keys back out of it.
///
/// Gated on ALPHADCP_KDM_ROUNDTRIP=1 because it reads the operator's signer
/// chain (read only — nothing is regenerated, and nothing is written to the
/// content-key store or the real address book).
@MainActor
final class KeyManagementRoundTripTests: XCTestCase {

    func testADKDMIssuedFromTheAddressBookComesBackAsAKeySource() throws {
        guard ProcessInfo.processInfo.environment["ALPHADCP_KDM_ROUNDTRIP"] == "1" else {
            throw XCTSkip("set ALPHADCP_KDM_ROUNDTRIP=1 to use this Mac's signer")
        }
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("KeyRoundTrip-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let signer = try DCPSigner.shared()
        let store = KeyLibraryStore(root: work.appendingPathComponent("lib"))

        // Our own certificate, filed as a facility.
        let site = KeySite(kind: .facility, name: "Archive")
        try store.upsert(site)
        let report = try store.addCertificates([signer.leafCert], to: site.id)
        XCTAssertEqual(report.added.count, 1, "\(report.skipped)")
        let filed = try XCTUnwrap(store.library.site(id: site.id))

        let cpl = UUID()
        let hex = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        let bundle = DCPKeyBundle(packageName: "RoundTrip", contentTitle: "Round Trip",
                                  createdISO8601: "2026-10-16T00:00:00+00:00",
                                  keys: [.init(keyType: "MDIK", keyID: UUID(), keyHex: hex,
                                               cplID: cpl, assetID: UUID())])
        let now = Date()
        let outcomes = DCPKDMGenerator.generateBatch(
            bundle: bundle, targets: [store.target(for: filed.devices[0], in: filed)],
            notBefore: now.addingTimeInterval(-60), notAfter: now.addingTimeInterval(86_400),
            annotation: "DKDM — RoundTrip", signer: signer,
            intoDirectory: work.appendingPathComponent("out"))
        XCTAssertNil(outcomes.first?.failure)
        let file = try XCTUnwrap(outcomes.first?.written.first)
        XCTAssertEqual(file.deletingLastPathComponent().lastPathComponent, "Round Trip_Archive — \(filed.devices[0].name)")

        // Received back: kept in the library, readable as a key source.
        let (record, isNew) = try store.addReceivedDKDM(at: file) { url in
            let parsed = try DCPKDMParser.parse(url: url, signer: signer)
            return .init(contentTitle: parsed.contentTitle, cplID: parsed.cplID,
                         notBefore: parsed.notValidBefore, notAfter: parsed.notValidAfter,
                         keyCount: parsed.keyCount, recipientSubject: parsed.recipientSubjectName)
        }
        XCTAssertTrue(isNew)
        XCTAssertEqual(record.cplID, cpl)

        let keys = KeyManagementModel(store: store)
        let source = try keys.load(.dkdm(record.id))
        XCTAssertEqual(source.bundle.keys.first?.keyHex.lowercased(), hex)
        let window = try XCTUnwrap(source.window)
        XCTAssertEqual(window.upperBound.timeIntervalSince1970, now.addingTimeInterval(86_400).timeIntervalSince1970, accuracy: 1)
        XCTAssertTrue(KeyIssueCheck.isBlocking(KeyIssueCheck.window(
            notBefore: now, notAfter: now.addingTimeInterval(2 * 86_400), sourceWindow: window)),
            "a KDM may not outlive the DKDM it is issued from")
    }
}
