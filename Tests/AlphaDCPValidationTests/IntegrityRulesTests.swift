import XCTest
@testable import AlphaDCPValidation

/// Integrity is the one thing a validator can tell an operator that they can
/// act on immediately: the copy is bad, do it again. Each test here breaks a
/// package in exactly one way and asserts that the *matching* rule fires —
/// a hash rule that also fires on a truncated file would be right by accident
/// and would hide the cheaper, clearer size finding.
final class IntegrityRulesTests: XCTestCase {

    func testAMissingAssetIsReported() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) { $0.deleteTracks = ["sound"] }

        let report = ValidationEngine.validate(packageURL: pkg.root)

        let f = try XCTUnwrap(report.errors.first { $0.ruleID == "ST429-9-ASSET-PRESENT" })
        XCTAssertTrue(f.message.contains(try XCTUnwrap(pkg.fileNames["sound"])))
        XCTAssertEqual(report.verdict, .failed)
    }

    func testATruncatedAssetIsCaughtBySizeWithoutHashing() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url)
        try pkg.truncateTrack("picture", to: 1000)

        // .quick hashes nothing — the size rule alone must catch this, which
        // is what makes a pre-flight check worth running on a 200 GB package.
        let report = ValidationEngine.validate(packageURL: pkg.root, options: .quick)

        let size = try XCTUnwrap(report.errors.first { $0.ruleID == "ST429-8-SIZE" })
        XCTAssertTrue(size.detail?.contains("interrupted copy") ?? false)
        XCTAssertFalse(report.findings.contains { $0.ruleID == "ST429-8-HASH" })
    }

    func testAFlippedByteIsCaughtOnlyByTheHash() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url)
        try pkg.corruptTrack("subtitle")

        // Size is unchanged, so a quick check cannot see it…
        let quick = ValidationEngine.validate(packageURL: pkg.root, options: .quick)
        XCTAssertEqual(quick.verdict, .success)

        // …and a thorough one must.
        let thorough = ValidationEngine.validate(packageURL: pkg.root, options: .thorough)
        let f = try XCTUnwrap(thorough.errors.first { $0.ruleID == "ST429-8-HASH" })
        XCTAssertTrue(f.message.contains(try XCTUnwrap(pkg.fileNames["subtitle"])))
        XCTAssertTrue(f.detail?.contains("Computed") ?? false,
                      "the report must show both hashes so the operator can verify us")
    }

    func testSkippedHashesAreReportedRatherThanPassedOver() throws {
        let tmp = TempDir()
        // Two files over the small-file limit, one under it.
        let pkg = try SyntheticPackage.make(in: tmp.url) {
            $0.tracks = [
                ("picture", "MainPicture", Data(repeating: 0xA1, count: 8192)),
                ("sound", "MainSound", Data(repeating: 0xB2, count: 8192)),
                ("subtitle", "MainSubtitle", Data(repeating: 0xC3, count: 64)),
            ]
        }

        let report = ValidationEngine.validate(
            packageURL: pkg.root,
            options: ValidationOptions(hashPolicy: .smallFilesOnly(maxBytes: 128)))

        // Three assets exceed 128 bytes: both 8 KiB tracks and the CPL, which
        // the PKL lists as an asset like any other.
        let note = try XCTUnwrap(report.notes.first { $0.ruleID == "ST429-8-HASH" })
        XCTAssertTrue(note.message.contains("3 large asset"), note.message)
        XCTAssertTrue(note.detail?.contains(try XCTUnwrap(pkg.fileNames["picture"])) ?? false)
        XCTAssertTrue(note.detail?.contains(try XCTUnwrap(pkg.fileNames["sound"])) ?? false)
        // "not checked" must never read as "verified".
        XCTAssertNotEqual(report.verdict, .failed)
    }

    func testALyingPackingListSizeIsAnError() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) {
            $0.lieAboutSize = ["sound": 999_999]
        }

        let report = ValidationEngine.validate(packageURL: pkg.root, options: .quick)

        let f = try XCTUnwrap(report.errors.first { $0.ruleID == "ST429-8-SIZE" })
        XCTAssertTrue(f.detail?.contains("999999 bytes") ?? false, f.detail ?? "—")
    }

    func testALyingPackingListHashIsAnError() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) {
            $0.lieAboutHash = ["subtitle": "AAAAAAAAAAAAAAAAAAAAAAAAAAA="]
        }

        let report = ValidationEngine.validate(packageURL: pkg.root, options: .thorough)

        XCTAssertTrue(report.errors.contains { $0.ruleID == "ST429-8-HASH" })
    }

    func testHashingIsStreamedNotLoadedWhole() throws {
        // A 12 MiB file exercises three read blocks; the assertion that matters
        // is that the streamed digest equals the one-shot digest.
        let tmp = TempDir()
        let url = tmp.url.appendingPathComponent("big.bin")
        var bytes = Data(count: 12 * 1024 * 1024)
        for i in stride(from: 0, to: bytes.count, by: 977) { bytes[i] = UInt8(i % 251) }
        try bytes.write(to: url)

        let streamed = AssetHasher.sha1Base64(of: url, blockSize: 4 * 1024 * 1024)
        let oneShot = AssetHasher.sha1Base64(of: url, blockSize: 64 * 1024 * 1024)
        XCTAssertEqual(streamed, oneShot)
        XCTAssertNotNil(streamed)
    }

    func testDuplicateAssetIDsAreReported() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url)
        // Duplicate the first Asset block in the ASSETMAP.
        let url = pkg.root.appendingPathComponent("ASSETMAP.xml")
        var xml = try String(contentsOf: url, encoding: .utf8)
        let open = try XCTUnwrap(xml.range(of: "<Asset>"))
        let close = try XCTUnwrap(xml.range(of: "</Asset>"))
        let block = String(xml[open.lowerBound..<close.upperBound])
        xml.replaceSubrange(close, with: "</Asset>\n" + block)
        try xml.write(to: url, atomically: true, encoding: .utf8)

        let report = ValidationEngine.validate(packageURL: pkg.root, options: .quick)

        XCTAssertTrue(report.errors.contains { $0.ruleID == "ST429-2-ASSET-ID-UNIQUE" })
    }
}
