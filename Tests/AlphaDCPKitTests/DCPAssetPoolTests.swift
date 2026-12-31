import XCTest
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// Tests for the asset pool: the model (`DCPPoolAsset`, `DCPAssetPool`) is
/// exercised with directly-built values, because the suite has no real MXF
/// fixtures. `DCPAssetImporter` is exercised only on paths that must fail
/// (nonexistent, garbage, unsupported) plus a plain XML, which needs no probe.
final class DCPAssetPoolTests: XCTestCase {

    // MARK: Fixtures

    private func makeAsset(kind: DCPAssetKind = .picture,
                           name: String = "reel1.mxf",
                           editRateNum: Int = 24, editRateDen: Int = 1,
                           durationEditUnits: Int = 48) -> DCPPoolAsset {
        DCPPoolAsset(name: name, kind: kind, path: "/tmp/\(name)",
                     editRateNum: editRateNum, editRateDen: editRateDen,
                     durationEditUnits: durationEditUnits)
    }

    private func makeEncryptedAsset() -> DCPPoolAsset {
        DCPPoolAsset(name: "enc_pic.mxf", kind: .picture,
                     path: "/tmp/enc_pic.mxf",
                     editRateNum: 24, editRateDen: 1, durationEditUnits: 240,
                     assetUUID: UUID(), isEncrypted: true, keyID: UUID(),
                     language: "en", essenceTypeLabel: "JPEG 2000 pictures")
    }

    /// Writes `contents` to a unique temp file and returns its URL.
    private func makeTempFile(name: String, contents: String) throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("DCPAssetPoolTests-\(UUID().uuidString)-\(name)")
        try contents.write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // MARK: Pool add / remove / lookup / filter

    func testAddAppends() {
        var pool = DCPAssetPool()
        let asset = makeAsset()
        pool.add(asset)
        XCTAssertEqual(pool.assets, [asset])
    }

    func testRemoveReturnsRemovedAsset() {
        let asset = makeAsset()
        var pool = DCPAssetPool(assets: [asset, makeAsset(name: "other.mxf")])
        let removed = pool.remove(id: asset.id)
        XCTAssertEqual(removed, asset)
        XCTAssertEqual(pool.assets.count, 1)
        XCTAssertNil(pool.asset(id: asset.id))
    }

    func testRemoveUnknownIDReturnsNil() {
        var pool = DCPAssetPool(assets: [makeAsset()])
        XCTAssertNil(pool.remove(id: UUID()))
        XCTAssertEqual(pool.assets.count, 1)
    }

    func testLookupByID() {
        let a = makeAsset(name: "a.mxf")
        let b = makeAsset(name: "b.mxf")
        let pool = DCPAssetPool(assets: [a, b])
        XCTAssertEqual(pool.asset(id: b.id), b)
        XCTAssertNil(pool.asset(id: UUID()))
    }

    func testFilterByKind() {
        let pic = makeAsset(kind: .picture, name: "p.mxf")
        let snd = makeAsset(kind: .sound, name: "s.mxf")
        let sub = makeAsset(kind: .subtitle, name: "t.mxf")
        let pool = DCPAssetPool(assets: [pic, snd, sub])
        XCTAssertEqual(pool.assets(ofKind: .picture), [pic])
        XCTAssertEqual(pool.assets(ofKind: .sound), [snd])
        XCTAssertEqual(pool.assets(ofKind: .subtitle), [sub])
    }

    func testTotalDurationPerKind() {
        // Two 24 fps pictures: 48 + 24 edit units = 3 s. Sound kept separate.
        let p1 = makeAsset(kind: .picture, name: "p1.mxf", durationEditUnits: 48)
        let p2 = makeAsset(kind: .picture, name: "p2.mxf", durationEditUnits: 24)
        let snd = makeAsset(kind: .sound, name: "s.mxf", durationEditUnits: 96)
        let pool = DCPAssetPool(assets: [p1, p2, snd])
        XCTAssertEqual(pool.totalDurationSeconds(ofKind: .picture), 3.0, accuracy: 0.001)
        XCTAssertEqual(pool.totalDurationSeconds(ofKind: .sound), 4.0, accuracy: 0.001)
        XCTAssertEqual(pool.totalDurationSeconds(ofKind: .subtitle), 0.0, accuracy: 0.001)
    }

    // MARK: Codable

    func testCodableRoundTripIncludingEncryptedAsset() throws {
        let pool = DCPAssetPool(assets: [makeAsset(), makeEncryptedAsset()])
        let data = try JSONEncoder().encode(pool)
        let decoded = try JSONDecoder().decode(DCPAssetPool.self, from: data)
        XCTAssertEqual(decoded, pool)
        XCTAssertTrue(decoded.assets[1].isEncrypted)
        XCTAssertEqual(decoded.assets[1].keyID, pool.assets[1].keyID)
    }

    func testEncodedPoolContainsNoKeyMaterial() throws {
        // The pool may record that an asset is encrypted and which keyID a KDM
        // must cover — but never key material, and never the raw probe dump.
        let pool = DCPAssetPool(assets: [makeEncryptedAsset()])
        let data = try JSONEncoder().encode(pool)
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(json.contains("keyID"), "keyID is display metadata and should round-trip")
        XCTAssertTrue(json.contains("\"isEncrypted\":true"))
        XCTAssertFalse(json.contains("rawOutput"), "probe output must not be persisted")
        XCTAssertFalse(json.contains("keyMaterial"))
        XCTAssertFalse(json.contains("PlaintextKey"))
    }

    // MARK: assetRef()

    func testAssetRefCarriesFields() {
        let assetUUID = UUID()
        var asset = makeAsset(editRateNum: 24, editRateDen: 1, durationEditUnits: 240)
        asset.assetUUID = assetUUID
        asset.language = "fr"
        let ref = asset.assetRef()
        XCTAssertEqual(ref.kind, asset.kind)
        XCTAssertEqual(ref.editRateNum, 24)
        XCTAssertEqual(ref.editRateDen, 1)
        XCTAssertEqual(ref.duration, 240)
        XCTAssertEqual(ref.intrinsicDuration, 240)
        XCTAssertEqual(ref.entryPoint, 0)
        XCTAssertEqual(ref.filePath, asset.path)
        XCTAssertEqual(ref.language, "fr")
        XCTAssertEqual(ref.uuid, assetUUID, "ref should reuse the MXF-internal AssetUUID")
    }

    /// The picture geometry has to travel with the ref, because the CPL is
    /// written from the ref and ST 429-7 requires both elements on
    /// MainPicture. It did not: the pool knew the aspect and frame rate (the
    /// Bin row and the inspector both showed them), `assetRef()` dropped them,
    /// and a reel whose picture came from the Bin shipped a MainPicture with
    /// neither — which failed easyDCP and ClairMeta on a schema error.
    func testAssetRefCarriesPictureGeometry() {
        var asset = makeAsset(kind: .picture)
        asset.aspectRaw = "2048 858"
        asset.frameRateRaw = "24 1"
        let ref = asset.assetRef()
        XCTAssertEqual(ref.aspectRaw, "2048 858")
        XCTAssertEqual(ref.frameRateRaw, "24 1")
    }

    /// Sound and subtitle assets have no picture geometry; a MainSound
    /// carrying a ScreenAspectRatio breaks its own element sequence.
    func testAssetRefLeavesGeometryOffNonPictureAssets() {
        var asset = makeAsset(kind: .sound, name: "reel1_audio.mxf")
        asset.aspectRaw = "2048 858"
        asset.frameRateRaw = "24 1"
        let ref = asset.assetRef()
        XCTAssertNil(ref.aspectRaw)
        XCTAssertNil(ref.frameRateRaw)
    }

    /// Nothing to repair when the pool already knows, and nothing to repair
    /// when the file is not there — the caller must not be handed a "fix" that
    /// blanks what it had.
    func testGeometryRepairIsANoOpWhenAlreadyKnown() {
        var asset = makeAsset(kind: .picture)
        asset.aspectRaw = "2048 858"
        asset.frameRateRaw = "24 1"
        XCTAssertNil(asset.probedPictureGeometry())
    }

    func testGeometryRepairIsANoOpWithoutAFile() {
        let asset = makeAsset(kind: .picture)   // /tmp/reel1.mxf does not exist
        XCTAssertNil(asset.probedPictureGeometry())
    }

    func testAssetRefCarriesKeyIDOnlyWhenEncrypted() {
        let keyID = UUID()
        var plain = makeAsset()
        plain.keyID = keyID
        XCTAssertNil(plain.assetRef().keyID,
                     "a keyID on an unencrypted asset must not leak into the CPL ref")
        let encrypted = makeEncryptedAsset()
        XCTAssertEqual(encrypted.assetRef().keyID, encrypted.keyID)
    }

    // MARK: Duration helpers

    func testDurationSecondsNonIntegerRate() {
        // 24000 edit units at 24000/1001 fps is exactly 1001 seconds.
        let asset = makeAsset(editRateNum: 24000, editRateDen: 1001,
                              durationEditUnits: 24000)
        XCTAssertEqual(asset.durationSeconds, 1001.0, accuracy: 0.001)
        XCTAssertEqual(asset.editRateFPS, 24000.0 / 1001.0, accuracy: 0.0001)
    }

    func testFormattedDuration() {
        // 90 s + 12 frames at 24 fps.
        let asset = makeAsset(durationEditUnits: 24 * 90 + 12)
        XCTAssertEqual(asset.formattedDuration, "0:01:30:12")
    }

    func testFormattedDurationNonIntegerRate() {
        // 24000 edit units at 24000/1001 ≈ 16 min 41 s, 0 leftover frames.
        let asset = makeAsset(editRateNum: 24000, editRateDen: 1001,
                              durationEditUnits: 24000)
        XCTAssertEqual(asset.formattedDuration, "0:16:41:00")
    }

    func testZeroDurationFormatsAsZero() {
        let asset = makeAsset(durationEditUnits: 0)
        XCTAssertEqual(asset.formattedDuration, "0:00:00:00")
        XCTAssertEqual(asset.durationSeconds, 0)
    }

    // MARK: Importer

    func testImportNonexistentPathFails() {
        let url = URL(fileURLWithPath: "/tmp/definitely-not-there-\(UUID().uuidString).mxf")
        XCTAssertThrowsError(try DCPAssetImporter.importAsset(at: url)) { error in
            guard case DCPAssetImporter.ImportError.notFound = error else {
                return XCTFail("expected .notFound, got \(error)")
            }
        }
    }

    func testImportUnsupportedExtensionThrows() throws {
        let url = try makeTempFile(name: "notes.txt", contents: "hello")
        XCTAssertThrowsError(try DCPAssetImporter.importAsset(at: url)) { error in
            guard case DCPAssetImporter.ImportError.unsupportedKind = error else {
                return XCTFail("expected .unsupportedKind, got \(error)")
            }
        }
    }

    func testImportXMLRecordsZeroDuration() throws {
        // A plain timed-text XML cannot be probed: kind subtitle, duration 0.
        let url = try makeTempFile(name: "subs.xml",
                                   contents: "<?xml version=\"1.0\"?><dcst></dcst>")
        let asset = try DCPAssetImporter.importAsset(at: url)
        XCTAssertEqual(asset.kind, .subtitle)
        XCTAssertEqual(asset.durationEditUnits, 0)
        XCTAssertEqual(asset.durationSeconds, 0)
        XCTAssertEqual(asset.name, url.lastPathComponent)
        XCTAssertEqual(asset.path, url.path)
        XCTAssertFalse(asset.isEncrypted)
    }

    /// A real subtitle MXF must come in as a SUBTITLE asset, keeping the
    /// encryption facts the reel editor and the exporter need. Import Subtitles…
    /// used to answer this file with "unrecognised subtitle format", because no
    /// format importer claims the extension and nothing routed it here.
    /// Where SwiftPM put the AlphaShared checkout for this build.
    ///
    /// Tests that need a real file out of the shared package cannot use
    /// `#filePath` any more: that walks to *this* package's root, and the
    /// shared tree is no longer under it. The checkout sits beside the build
    /// directory, so find the package root and descend into it.
    static let alphaSharedCheckout: URL? = {
        var dir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // AlphaDCPKitTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // package root
        for _ in 0..<4 {
            // A resolved checkout, or the clone `swift package edit` links
            // in its place — which takes the checkout away.
            for place in [".build/checkouts/AlphaShared", "Packages/AlphaShared"] {
                let candidate = dir.appendingPathComponent(place)
                if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            }
            dir = dir.deletingLastPathComponent()
        }
        return nil
    }()

    func testImportRealSubtitleMXFAsAnAsset() throws {
        // Both inputs used to be siblings in the monorepo and are now in the
        // shared package, which arrives here as a SwiftPM checkout. asdcp-info
        // is committed, so it is genuinely present; the sample MXF is local
        // reference media that is in no repository at all, so point at it with
        // ALPHADCP_SAMPLES if you have it.
        let samplesRoot = ProcessInfo.processInfo.environment["ALPHADCP_SAMPLES"]
            .map { URL(fileURLWithPath: $0) }
            ?? Self.alphaSharedCheckout?.appendingPathComponent("samples")
        // No samples folder named and no AlphaShared to look in: nothing to
        // read, which is a skip like the missing file below, not a failure.
        let sample = (samplesRoot ?? URL(fileURLWithPath: "/nonexistent"))
            .appendingPathComponent("encrypted_dcp/encrypted_sub.mxf").standardized
        try XCTSkipUnless(FileManager.default.fileExists(atPath: sample.path),
                          "sample subtitle MXF not present — set ALPHADCP_SAMPLES to a samples/ directory containing encrypted_dcp/encrypted_sub.mxf")
        guard let shared = Self.alphaSharedCheckout else {
            throw XCTSkip("AlphaShared not found beside the package: no asdcp-info to read the sample with")
        }
        let info = shared
            .appendingPathComponent("Sources/AlphaSubToolBinaries/Resources/asdcp/asdcp-info").standardized
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: info.path),
                          "asdcp-info not executable in the AlphaShared checkout")
        MXFProbe.asdcpInfoOverride = info.path
        defer { MXFProbe.asdcpInfoOverride = nil }

        let asset = try DCPAssetImporter.importAsset(at: sample)
        XCTAssertEqual(asset.kind, .subtitle)
        XCTAssertEqual(asset.name, "encrypted_sub.mxf")
        XCTAssertTrue(asset.isEncrypted, "the encryption facts must survive the import")
        XCTAssertNotNil(asset.keyID)
        XCTAssertGreaterThan(asset.durationEditUnits, 0)
    }

    func testImportAssetsContinuesPastBadFiles() throws {
        let goodXML = try makeTempFile(name: "subs.xml",
                                       contents: "<?xml version=\"1.0\"?><dcst></dcst>")
        let garbageMXF = try makeTempFile(name: "garbage.mxf",
                                          contents: "this is not an MXF file")
        let missing = URL(fileURLWithPath: "/tmp/missing-\(UUID().uuidString).mxf")
        let unsupported = try makeTempFile(name: "clip.mov", contents: "")

        let result = DCPAssetImporter.importAssets(
            at: [garbageMXF, goodXML, missing, unsupported])

        XCTAssertEqual(result.assets.count, 1)
        XCTAssertEqual(result.assets.first?.kind, .subtitle)
        XCTAssertEqual(result.failures.count, 3)
        // Failures arrive in input order, each with a readable reason.
        XCTAssertEqual(result.failures.map { $0.0 }, [garbageMXF, missing, unsupported])
        for (_, reason) in result.failures {
            XCTAssertFalse(reason.isEmpty)
        }
    }

    // MARK: WAV import (audio routing sources)

    /// Writes a minimal PCM WAV (RIFF/fmt/data) with one second of silence
    /// and returns its URL.
    private func makeWAVFile(name: String, channels: Int = 1,
                             sampleRate: Int = 48000, bits: Int = 24) throws -> URL {
        let dataSize = sampleRate * channels * (bits / 8)
        var bytes = [UInt8]()
        func append(_ string: String) { bytes.append(contentsOf: string.utf8) }
        func appendU32(_ value: Int) {
            bytes.append(contentsOf: (0..<4).map { UInt8((value >> (8 * $0)) & 0xFF) })
        }
        func appendU16(_ value: Int) {
            bytes.append(contentsOf: (0..<2).map { UInt8((value >> (8 * $0)) & 0xFF) })
        }
        append("RIFF"); appendU32(36 + dataSize); append("WAVE")
        append("fmt "); appendU32(16)
        appendU16(1); appendU16(channels); appendU32(sampleRate)
        appendU32(sampleRate * channels * (bits / 8))
        appendU16(channels * (bits / 8)); appendU16(bits)
        append("data"); appendU32(dataSize)
        bytes.append(contentsOf: [UInt8](repeating: 0, count: 256))

        // Unique DIRECTORY, not a unique filename: the pool records the
        // asset's name from the file, and a UUID-prefixed filename would make
        // "the bin shows what the user dropped" untestable.
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("DCPAssetPoolTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return url
    }

    func testImportWAVLandsInPoolAsSoundAsset() throws {
        // The case the whole feature hangs on: a WAV dropped in the audio
        // import must actually land in the bin, not be rejected.
        let url = try makeWAVFile(name: "Mix_L.wav", channels: 1)
        let asset = try DCPAssetImporter.importAsset(at: url)

        XCTAssertEqual(asset.kind, .sound)
        XCTAssertEqual(asset.name, "Mix_L.wav")
        XCTAssertEqual(asset.path, url.path)
        XCTAssertEqual(asset.channelCount, 1)
        XCTAssertEqual(asset.editRateNum, 48000)
        XCTAssertEqual(asset.editRateDen, 1,
                       "a WAV's pool edit rate is its sample rate, so duration stays sample-accurate")
        XCTAssertEqual(asset.durationSeconds, 1.0, accuracy: 0.001)
        XCTAssertFalse(asset.essenceTypeLabel.isEmpty)
        XCTAssertFalse(asset.canPlaceOnReel,
                       "an unwrapped WAV is a routing source, not reel essence")
        XCTAssertNil(asset.assetUUID, "a WAV has no MXF-internal UUID")
    }

    func testImportWAVStereoRecordsChannelCount() throws {
        let url = try makeWAVFile(name: "stereo.wav", channels: 2)
        let asset = try DCPAssetImporter.importAsset(at: url)
        XCTAssertEqual(asset.channelCount, 2)
    }

    func testImportUnparseableWAVThrows() throws {
        let url = try makeTempFile(name: "broken.wav", contents: "this is not a WAV file")
        XCTAssertThrowsError(try DCPAssetImporter.importAsset(at: url)) { error in
            guard case DCPAssetImporter.ImportError.unreadableWAV = error else {
                return XCTFail("expected .unreadableWAV, got \(error)")
            }
        }
    }

    func testWrappedSoundMXFStaysPlaceable() {
        // The control for canPlaceOnReel: the refusal must be scoped to
        // unwrapped sources, not sound assets in general.
        let mxf = makeAsset(kind: .sound, name: "reel1_audio.mxf")
        XCTAssertTrue(mxf.canPlaceOnReel)
        let wav = makeAsset(kind: .sound, name: "Mix_L.wav")
        XCTAssertFalse(wav.canPlaceOnReel)
    }
}
