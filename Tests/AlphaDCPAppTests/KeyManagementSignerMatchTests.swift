import XCTest
@testable import AlphaDCPApp
@testable import AlphaDCPKit

/// A shared library lists DKDMs received at every station; the issue page
/// must offer only those this station's signer can open. The signer is a
/// throwaway OpenSSL leaf in a temporary folder, never the real store.
@MainActor
final class KeyManagementSignerMatchTests: XCTestCase {

    private var work: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        work = fm.temporaryDirectory
            .appendingPathComponent("KeyManagementSignerMatchTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: work)
    }

    private func makeLeaf(cn: String) throws -> URL {
        let dir = work.appendingPathComponent("Signer-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        p.arguments = ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "leaf.key",
                       "-out", "leaf.pem", "-days", "30", "-subj", "/O=Test Facility/CN=\(cn)"]
        p.currentDirectoryURL = dir
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        return dir
    }

    private func addDKDM(_ title: String, to: String, in store: KeyLibraryStore) throws -> ReceivedDKDM {
        let file = work.appendingPathComponent("\(UUID().uuidString).xml")
        try Data("<DKDM>\(title)</DKDM>".utf8).write(to: file)
        return try store.addReceivedDKDM(at: file) { _ in
            .init(contentTitle: title, cplID: UUID(), notBefore: Date(),
                  notAfter: Date().addingTimeInterval(86_400), keyCount: 1, recipientSubject: to)
        }.dkdm
    }

    func testOnlyDKDMsForThisStationsSignerAreOfferedAsIssueSources() throws {
        let signerDir = try makeLeaf(cn: "CS.station.leaf")
        let ours = try XCTUnwrap(SignerIdentity.installed(inSignerDirectory: signerDir))
        let qualifier = try XCTUnwrap(ours.dnQualifier).replacingOccurrences(of: "+", with: "\\+")
        let store = KeyLibraryStore(root: work.appendingPathComponent("Library", isDirectory: true),
                                    station: "Station A")

        let mine = try addDKDM("Ours", to: "dnQualifier=\(qualifier),CN=CS.station.leaf,O=Test Facility", in: store)
        let theirs = try addDKDM("Theirs", to: "dnQualifier=bm90IG91cnM=,CN=CS.station.leaf,O=Test Facility", in: store)
        let unreadable = try addDKDM("Unknown", to: "—", in: store)

        let keys = KeyManagementModel(store: store, signerDirectory: signerDir)
        XCTAssertEqual(keys.recipientMatch(mine), .thisSigner)
        XCTAssertEqual(keys.recipientMatch(theirs), .anotherSigner)
        XCTAssertEqual(keys.recipientMatch(unreadable), .unknown)
        XCTAssertEqual(Set(keys.dkdmSources().map(\.title)), ["Ours", "Unknown"])
    }

    func testANewSignerIsReadAgainAfterTheSignerChanged() throws {
        let first = try makeLeaf(cn: "CS.first.leaf")
        let store = KeyLibraryStore(root: work.appendingPathComponent("Library", isDirectory: true),
                                    station: "Station A")
        let dkdm = try addDKDM("Film", to: "CN=CS.second.leaf", in: store)
        let keys = KeyManagementModel(store: store, signerDirectory: first)
        XCTAssertEqual(keys.recipientMatch(dkdm), .anotherSigner)

        // The signer sheet replaces the store's contents in place.
        let second = try makeLeaf(cn: "CS.second.leaf")
        try fm.removeItem(at: first.appendingPathComponent("leaf.pem"))
        try fm.copyItem(at: second.appendingPathComponent("leaf.pem"), to: first.appendingPathComponent("leaf.pem"))
        NotificationCenter.default.post(name: .dcpSignerDidChange, object: nil)
        XCTAssertEqual(keys.recipientMatch(dkdm), .thisSigner)
    }

    /// `DCPSigner.shared()` creates the signer on a station that had none,
    /// and renews one in place, without telling anyone. The model notices
    /// the file changed all the same.
    func testASignerCreatedOrRenewedWithoutNoticeIsReadAgain() throws {
        let dir = work.appendingPathComponent("NoSignerYet", isDirectory: true)
        let store = KeyLibraryStore(root: work.appendingPathComponent("Library", isDirectory: true),
                                    station: "Station A")
        let dkdm = try addDKDM("Film", to: "CN=CS.renewed.leaf", in: store)
        let keys = KeyManagementModel(store: store, signerDirectory: dir)
        XCTAssertNil(keys.stationSigner)
        XCTAssertEqual(keys.recipientMatch(dkdm), .unknown)

        // Created behind the model's back.
        let made = try makeLeaf(cn: "CS.renewed.leaf")
        try fm.moveItem(at: made, to: dir)
        XCTAssertEqual(keys.stationSigner?.commonName, "CS.renewed.leaf")
        XCTAssertEqual(keys.recipientMatch(dkdm), .thisSigner)

        // Renewed in place, under a new name.
        let renewed = try makeLeaf(cn: "CS.other.leaf")
        try fm.removeItem(at: dir.appendingPathComponent("leaf.pem"))
        try fm.copyItem(at: renewed.appendingPathComponent("leaf.pem"), to: dir.appendingPathComponent("leaf.pem"))
        XCTAssertEqual(keys.recipientMatch(dkdm), .anotherSigner)
    }

    /// Station B encrypted the film itself; a DKDM for it, addressed to
    /// station A, arrived through the shared library. B's own keys must
    /// stay on offer: the foreign DKDM replaces nothing here.
    func testADKDMForAnotherSignerDoesNotHideThisStationsOwnKeys() throws {
        let signerDir = try makeLeaf(cn: "CS.station-b.leaf")
        let library = work.appendingPathComponent("Library", isDirectory: true)
        // Received at station A, and reaching B through the shared library.
        let atA = KeyLibraryStore(root: library, station: "Station A")
        let file = work.appendingPathComponent("\(UUID().uuidString).xml")
        try Data("<DKDM>foreign</DKDM>".utf8).write(to: file)
        let cpl = UUID()
        _ = try atA.addReceivedDKDM(at: file) { _ in
            .init(contentTitle: "Film", cplID: cpl, notBefore: Date(), notAfter: Date().addingTimeInterval(86_400),
                  keyCount: 1, recipientSubject: "dnQualifier=bm90IG91cnM=,CN=CS.station-a.leaf")
        }
        let store = KeyLibraryStore(root: library, station: "Station B")
        let keys = KeyManagementModel(store: store, signerDirectory: signerDir)

        XCTAssertEqual(keys.cplsCoveredByDKDMs(), [])
        XCTAssertEqual(keys.dkdmSources(), [])
        XCTAssertEqual(keys.dkdmsForAnotherSigner, 1)
    }

    /// Station A received a DKDM, so its keys are in A's content-key store,
    /// bound by the DKDM's window. A then takes on the facility's signer,
    /// and the DKDM no longer matches. Its composition is still covered: the
    /// keys it put on this Mac must not reappear as a source with no window.
    func testADKDMReceivedHereStillCoversItsKeysAfterTheSignerChanged() throws {
        let signerDir = try makeLeaf(cn: "CS.facility.leaf")
        let store = KeyLibraryStore(root: work.appendingPathComponent("Library", isDirectory: true),
                                    station: "Station A")
        let file = work.appendingPathComponent("\(UUID().uuidString).xml")
        try Data("<DKDM>ours, before</DKDM>".utf8).write(to: file)
        let cpl = UUID()
        let dkdm = try store.addReceivedDKDM(at: file) { _ in
            .init(contentTitle: "Film", cplID: cpl, notBefore: Date(), notAfter: Date().addingTimeInterval(86_400),
                  keyCount: 1, recipientSubject: "dnQualifier=bm90IG91cnM=,CN=CS.station-a-own.leaf")
        }.dkdm
        XCTAssertEqual(dkdm.receivedBy, "Station A")
        let keys = KeyManagementModel(store: store, signerDirectory: signerDir)

        XCTAssertEqual(keys.recipientMatch(dkdm), .anotherSigner)
        XCTAssertEqual(keys.cplsCoveredByDKDMs(), [cpl.uuidString.lowercased()])
        XCTAssertEqual(keys.dkdmSources(), [], "still not offered: it no longer opens here")
    }

    /// "Issue Again" on a shared history record names a DKDM addressed to
    /// another station's signer. It is refused with that reason, not with a
    /// decryption error.
    func testADKDMForAnotherSignerIsRefusedWithTheReason() throws {
        let signerDir = try makeLeaf(cn: "CS.station-b.leaf")
        let library = work.appendingPathComponent("Library", isDirectory: true)
        let atA = KeyLibraryStore(root: library, station: "Station A")
        let dkdm = try addDKDM("Film", to: "dnQualifier=bm90IG91cnM=,CN=CS.station-a.leaf", in: atA)
        let keys = KeyManagementModel(store: KeyLibraryStore(root: library, station: "Station B"),
                                      signerDirectory: signerDir)

        let refusal = try XCTUnwrap(keys.refusal(for: .dkdm(dkdm.id)))
        XCTAssertTrue(refusal.contains("CS.station-a.leaf"), refusal)
        XCTAssertThrowsError(try keys.load(.dkdm(dkdm.id))) {
            XCTAssertEqual($0 as? KeyManagementModel.SourceError,
                           .addressedToAnotherSigner("dnQualifier=bm90IG91cnM=,CN=CS.station-a.leaf"))
        }
        XCTAssertNil(keys.refusal(for: nil))
    }

    /// The station whose self-signed signer every other station imported
    /// holds the right signer, and is not told otherwise.
    func testNoDKDMForAnotherSignerMeansNoWarning() throws {
        let signerDir = try makeLeaf(cn: "CS.station.leaf")
        let ours = try XCTUnwrap(SignerIdentity.installed(inSignerDirectory: signerDir))
        let store = KeyLibraryStore(root: work.appendingPathComponent("Library", isDirectory: true),
                                    station: "Station A")
        _ = try addDKDM("Ours", to: "dnQualifier=\(try XCTUnwrap(ours.dnQualifier)),CN=CS.station.leaf", in: store)
        let keys = KeyManagementModel(store: store, signerDirectory: signerDir)
        XCTAssertEqual(keys.dkdmsForAnotherSigner, 0)
    }
}
