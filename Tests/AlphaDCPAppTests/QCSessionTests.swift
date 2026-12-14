import XCTest
import AlphaSubDCPRead
@testable import AlphaDCPApp

/// The Quality Control window and section: progress, keys, the report beside
/// the package.
@MainActor
final class QCSessionTests: XCTestCase {

    // MARK: Progress

    func testTheOverallFractionFollowsTheHashingAndThePicture() {
        let sink = QCProgressSink(deep: true)
        sink.setStage(.clairMeta, .running)
        sink.setStage(.picture, .running)
        sink.clairMeta(.parsed(packageBytes: 1_000, fileCount: 4))
        sink.clairMeta(.module(name: "PackingList checks", index: 3, count: 10))
        XCTAssertEqual(sink.snapshot.clairMetaFraction, 0.15 * 0.3, accuracy: 1e-9)

        sink.clairMeta(.hashing(file: "pic.mxf", done: 500, size: 800))
        sink.clairMeta(.hashing(file: "snd.mxf", done: 200, size: 200))
        XCTAssertEqual(sink.snapshot.hashedBytes, 700)
        XCTAssertEqual(sink.snapshot.filesHashed, 1, "only the file hashed to its end")

        sink.picture(file: "pic.mxf", index: 1, count: 2, frame: 50, frames: 100)
        XCTAssertEqual(sink.snapshot.pictureFraction, 0.75, accuracy: 1e-9)

        let p = sink.snapshot
        XCTAssertEqual(p.fraction, 0.55 * p.clairMetaFraction + 0.40 * 0.75, accuracy: 1e-9)
        XCTAssertLessThan(p.fraction, 1, "never full before the report is written")

        sink.setStage(.report, .done)
        XCTAssertEqual(sink.snapshot.fraction, 1)
    }

    func testAHashEventNeverGoesBackwards() {
        let sink = QCProgressSink(deep: false)
        sink.clairMeta(.hashing(file: "a.mxf", done: 900, size: 1_000))
        sink.clairMeta(.hashing(file: "a.mxf", done: 400, size: 1_000))
        XCTAssertEqual(sink.snapshot.hashedBytes, 900)
    }

    func testTheTimeLeftComesFromThePaceSoFar() {
        var estimate = QCTimeEstimate()
        estimate.update(elapsed: 1, fraction: 0.05, bytes: 0)
        XCTAssertNil(estimate.remaining, "too early to say")
        estimate.update(elapsed: 10, fraction: 0.25, bytes: 1_000_000)
        XCTAssertEqual(estimate.remaining ?? 0, 30, accuracy: 0.001, "a quarter in 10 s: 30 s to go")
        XCTAssertEqual(QCProgressView.clock(3_725), "1:02:05")
        XCTAssertEqual(QCProgressView.clock(125), "02:05")
    }

    // MARK: Keys

    func testTheKeyIDsOfACPLAreRead() {
        let cpl = """
        <CompositionPlaylist xmlns="http://www.smpte-ra.org/schemas/429-7/2006/CPL">
          <MainPicture><Id>urn:uuid:11111111-1111-1111-1111-111111111111</Id>
            <KeyId>urn:uuid:A1B2C3D4-0000-4000-8000-000000000001</KeyId></MainPicture>
          <cpl:MainSound><cpl:KeyId>urn:uuid:a1b2c3d4-0000-4000-8000-000000000002</cpl:KeyId></cpl:MainSound>
        </CompositionPlaylist>
        """
        XCTAssertEqual(QCKeys.keyIDs(inCPL: cpl), [
            UUID(uuidString: "A1B2C3D4-0000-4000-8000-000000000001")!,
            UUID(uuidString: "A1B2C3D4-0000-4000-8000-000000000002")!,
        ])
        XCTAssertTrue(QCKeys.keyIDs(inCPL: "<CompositionPlaylist><Id>x</Id></CompositionPlaylist>").isEmpty)
    }

    func testTheReportGoesBesideThePackage() {
        let url = DCPQCSession.reportURL(besidePackageAt: URL(fileURLWithPath: "/Volumes/D/Film_SHR_OV"))
        XCTAssertEqual(url.path, "/Volumes/D/Film_SHR_OV_QC.html")
    }

    /// An encrypted package whose .dcpdig sits beside it, as AlphaDCP writes
    /// it at export: its key is found without asking.
    func testTheKeyFileBesideAnEncryptedPackageIsFound() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("qc-keys-\(UUID().uuidString)")
        let package = folder.appendingPathComponent("Film_FTR_OV")
        try fm.createDirectory(at: package, withIntermediateDirectories: true)
        addTeardownBlock { try? fm.removeItem(at: folder) }
        let keyID = UUID(), cplID = UUID(), assetID = UUID()
        try """
        <CompositionPlaylist xmlns="http://www.smpte-ra.org/schemas/429-7/2006/CPL"><Id>urn:uuid:\(cplID)</Id>
        <MainPicture><Id>urn:uuid:\(assetID)</Id><KeyId>urn:uuid:\(keyID)</KeyId></MainPicture></CompositionPlaylist>
        """.write(to: package.appendingPathComponent("cpl.xml"), atomically: true, encoding: .utf8)

        let needed = QCKeys.requiredKeyIDs(packageURL: package)
        XCTAssertEqual(needed, [keyID])
        XCTAssertTrue(QCKeys.resolve(needed: needed, session: [:], packageURL: package).keys.isEmpty
                      || !DCPKeyBundle.allStored().isEmpty, "nothing beside it yet")

        let hex = "00112233445566778899aabbccddeeff"
        let bundle = DCPKeyBundle(packageName: "Film_FTR_OV", contentTitle: "Film_FTR_OV",
                                  createdISO8601: "2026-11-17T10:00:00+00:00",
                                  keys: [.init(keyID: keyID, keyHex: hex, cplID: cplID, assetID: assetID)])
        try Data(bundle.dcpDigXML().utf8).write(to: folder.appendingPathComponent("Film_FTR_OV.dcpdig"))

        let found = QCKeys.resolve(needed: needed, session: [:], packageURL: package)
        XCTAssertEqual(found.keys.count, 1)
        XCTAssertEqual(found.keys[keyID]?.count, 16)

        let fromSession = QCKeys.resolve(needed: needed, session: [keyID: Data(count: 16), UUID(): Data(count: 16)],
                                         packageURL: package)
        XCTAssertEqual(Array(fromSession.keys.keys), [keyID], "only the keys this package names are taken")
    }

    // MARK: A real package, on demand
    //
    // QC_SAMPLE_PACKAGE=<a DCP folder>. It is copied to a temporary folder
    // first: the run writes its report beside the package it checks. The
    // bundled asdcp tools of an installed AlphaDCP are used when present.

    func testARunReportsItsProgressAndWritesItsReport() async throws {
        guard let source = ProcessInfo.processInfo.environment["QC_SAMPLE_PACKAGE"] else {
            throw XCTSkip("set QC_SAMPLE_PACKAGE to a DCP folder")
        }
        guard DCPValidator.resolvePython() != nil else { throw XCTSkip("no ClairMeta") }
        let tool = "/Applications/AlphaDCP.app/Contents/Resources/AlphaShared_AlphaSubToolBinaries.bundle/asdcp/asdcp-info"
        if FileManager.default.fileExists(atPath: tool) {
            MXFProbe.asdcpInfoOverride = tool
            addTeardownBlock { MXFProbe.asdcpInfoOverride = nil }
        }
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("qc-\(UUID().uuidString)")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? fm.removeItem(at: folder) }
        let package = folder.appendingPathComponent(URL(fileURLWithPath: source).lastPathComponent)
        try fm.copyItem(at: URL(fileURLWithPath: source), to: package)

        let session = DCPQCSession()
        let done = expectation(description: "QC finished")
        let started = Date()
        session.start(packageURL: package, deep: true, askForKeys: false) { _, _ in done.fulfill() }
        XCTAssertEqual(session.phase, .running)
        await fulfillment(of: [done], timeout: 900)
        print("QC took \(Date().timeIntervalSince(started)) s — \(session.report?.summary ?? "")")
        for finding in session.report?.errors ?? [] { print("QC error — \(finding.check): \(finding.message)") }

        XCTAssertEqual(session.phase, .finished)
        XCTAssertNil(session.report?.toolError)
        let saved = try XCTUnwrap(session.savedReportURL)
        XCTAssertEqual(saved, DCPQCSession.reportURL(besidePackageAt: package))
        XCTAssertTrue(fm.fileExists(atPath: saved.path))
        let p = session.progress
        XCTAssertEqual(p.fraction, 1)
        XCTAssertGreaterThan(p.packageBytes, 0)
        XCTAssertGreaterThan(p.hashedBytes, p.packageBytes / 2, "the track files' hashing is reported")
        XCTAssertGreaterThan(p.pictureCount, 0, "the picture scan reported its track files")
        for stage in QCProgress.Stage.allCases {
            XCTAssertEqual(p.state(stage), .done, "\(stage)")
        }
    }
}
