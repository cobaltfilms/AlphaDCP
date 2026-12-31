import XCTest
import AlphaSubDCPRead
import AlphaSubDCPNaming
import AlphaSubDCPWrite
@testable import AlphaDCPKit

/// Hearing a linked source before export, and choosing where each reel starts
/// in it. The preview is one track file per source; each reel keeps its own
/// window into it, exactly as it will at export.
final class SourcePreviewTests: XCTestCase {

    private var dir: URL!
    private var cache: URL { dir.appendingPathComponent("cache") }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SourcePreviewTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// A real 48 kHz / 24-bit PCM WAV of `frames` edit units at 25 fps.
    @discardableResult
    private func makeWAV(_ name: String, channels: Int, frames: Int) -> String {
        let dataSize = frames * 1920 * channels * 3
        var bytes = [UInt8]()
        func append(_ s: String) { bytes.append(contentsOf: s.utf8) }
        func u32(_ v: Int) { bytes.append(contentsOf: (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) }) }
        func u16(_ v: Int) { bytes.append(contentsOf: (0..<2).map { UInt8((v >> (8 * $0)) & 0xFF) }) }
        append("RIFF"); u32(36 + dataSize); append("WAVE")
        append("fmt "); u32(16); u16(1); u16(channels); u32(48000)
        u32(48000 * channels * 3); u16(channels * 3); u16(24)
        append("data"); u32(dataSize)
        bytes.append(contentsOf: [UInt8](repeating: 0, count: dataSize))
        let url = dir.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: Data(bytes))
        return url.path
    }

    private func source(_ path: String, channels: Int) throws -> DCPSoundSource {
        let probe = try XCTUnwrap(DCPWAVProbe.probe(URL(fileURLWithPath: path)))
        return try XCTUnwrap(DCPSoundSource(routing: DCPAudioRouting().adding(
            sourceAt: path, channelCount: channels, profile: .smpte422,
            bitDepth: probe.bitsPerSample, sampleRateHz: probe.sampleRateHz,
            durationSeconds: probe.durationSeconds)))
    }

    /// Reels of 4 and 6 frames at 25 fps, both playing one 10-frame mix —
    /// reel 2 carrying on where reel 1 stops.
    private func continuousMix() throws -> (DCPProjectStore, DCPComposition) {
        let reels = [4, 6].map { d in
            DCPReel(picture: DCPAssetRef(kind: .picture, editRateNum: 25, intrinsicDuration: d, duration: d))
        }
        var composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "CPL", reels: reels)
        composition.editRateNum = 25
        var project = DCPProject(title: "Film", compositions: [composition])
        project.profile = .smpte422
        let store = DCPProjectStore(project: project)
        let id = store.addSoundSource(try source(makeWAV("mix.wav", channels: 6, frames: 10), channels: 6))
        store.placeSoundSource(id, onReel: 0, of: composition.uuid)
        store.placeSoundSource(id, onReel: 1, of: composition.uuid)
        var placed = store.project.compositions[0]
        let next = try XCTUnwrap(placed.continuationEntryPoint(forSoundOf: 1))
        placed.setSoundEntryPoint(next, reel: 1)
        return (store, placed)
    }

    private func previews() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: cache.path)) ?? [])
            .filter { $0.hasSuffix(".mxf") }
    }

    // MARK: Entry points

    func testContinuingFromThePreviousReelStartsWhereItStops() throws {
        let (_, composition) = try continuousMix()
        XCTAssertEqual(composition.reels.map { $0.sound?.entryPoint }, [0, 4])
        XCTAssertNil(composition.continuationEntryPoint(forSoundOf: 0), "the first reel has no reel before it")
    }

    func testAnotherSourceOnThePreviousReelIsNoContinuation() throws {
        let (store, composition) = try continuousMix()
        let other = store.addSoundSource(try source(makeWAV("other.wav", channels: 6, frames: 10), channels: 6))
        store.placeSoundSource(other, onReel: 0, of: composition.uuid)
        XCTAssertNil(store.project.compositions[0].continuationEntryPoint(forSoundOf: 1))
    }

    func testAnEntryPointIsKeptInsideTheSource() throws {
        var (_, composition) = try continuousMix()
        XCTAssertEqual(composition.setSoundEntryPoint(100, reel: 1), 4, "10-frame source, 6-frame reel")
        XCTAssertEqual(composition.setSoundEntryPoint(-3, reel: 1), 0)
        XCTAssertEqual(composition.reels[1].sound?.duration, 6, "the reel is never shortened to fit")
        composition.reels[0].sound = DCPAssetRef(kind: .sound, editRateNum: 25, intrinsicDuration: 4, duration: 4)
        XCTAssertNil(composition.setSoundEntryPoint(1, reel: 0), "a track file's entry point is not this control's")
    }

    // MARK: Preview

    func testTwoReelsOfOneSourceShareOnePreview() throws {
        let (store, composition) = try continuousMix()
        XCTAssertTrue(DCPSourcePreview.needsWriting(composition, project: store.project, cache: cache))

        let playable = try DCPSourcePreview.playable(composition, project: store.project, cache: cache)

        XCTAssertEqual(previews().count, 1)
        let refs = playable.reels.compactMap(\.sound)
        XCTAssertEqual(Set(refs.compactMap(\.filePath)).count, 1, "one file for the source")
        XCTAssertEqual(refs.map(\.entryPoint), [0, 4], "each reel keeps its own window")
        XCTAssertEqual(refs.map(\.duration), [4, 6])
        XCTAssertEqual(refs.map(\.intrinsicDuration), [10, 10])
        XCTAssertEqual(refs.map(\.uuid), composition.reels.compactMap { $0.sound?.uuid })
        let layout = try XCTUnwrap(SMPTEMXFWriter.probePCM(URL(fileURLWithPath: try XCTUnwrap(refs[0].filePath))))
        XCTAssertEqual(layout.channelCount, 6)
        XCTAssertEqual(layout.durationSeconds, 10.0 / 25, accuracy: 0.001)
        XCTAssertFalse(DCPSourcePreview.needsWriting(composition, project: store.project, cache: cache))
    }

    func testMovingAnEntryPointReusesThePreview() throws {
        var (store, composition) = try continuousMix()
        let first = try DCPSourcePreview.playable(composition, project: store.project, cache: cache)
        let path = try XCTUnwrap(first.reels[0].sound?.filePath)
        // The file's identity, not its date: a reused preview has its date
        // moved forward (`DiskCacheJanitor.markUsed`), a rewritten one is a
        // new file moved into place.
        let written = try FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? Int

        composition.setSoundEntryPoint(2, reel: 1)
        let second = try DCPSourcePreview.playable(composition, project: store.project, cache: cache)

        XCTAssertEqual(second.reels[1].sound?.filePath, path)
        XCTAssertEqual(second.reels[1].sound?.entryPoint, 2)
        XCTAssertNotNil(written)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? Int, written)
    }

    func testAChangedSourceReplacesItsPreview() throws {
        let (store, composition) = try continuousMix()
        let before = try DCPSourcePreview.playable(composition, project: store.project, cache: cache)
            .reels[0].sound?.filePath
        makeWAV("mix.wav", channels: 6, frames: 12)       // the mix was re-rendered, longer

        let after = try DCPSourcePreview.playable(composition, project: store.project, cache: cache)
            .reels[0].sound?.filePath

        XCTAssertNotEqual(after, before)
        XCTAssertEqual(previews().count, 1, "the stale preview is removed")
    }

    /// The launch sweep takes an interrupted preview's scratch whatever its
    /// age, and it runs beside a project opened at launch — whose sound is
    /// prepared at once. It took the folder that preview was working in, and
    /// the viewer said the sound "could not be read as a WAV" (seen
    /// 2026-12-30, relaunching after an export stopped by Quit).
    func testTheLaunchSweepLeavesAPreviewBeingWrittenAlone() throws {
        let (store, composition) = try continuousMix()
        let suite = "SourcePreviewTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let temporary = dir.appendingPathComponent("tmp")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        // An interrupted preview's leftovers, to show the sweep still works.
        try FileManager.default.createDirectory(at: cache.appendingPathComponent("prep-DEAD"),
                                                withIntermediateDirectories: true)
        var sweeps = 0
        var scratchSeen = false
        let cache = self.cache

        let playable = try DCPSourcePreview.playable(composition, project: store.project, cache: cache) { _, _ in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: cache.path)) ?? []
            scratchSeen = scratchSeen || names.contains { $0.hasPrefix("prep-") && $0 != "prep-DEAD" }
                || names.contains { $0.hasSuffix(".partial") }
            ExportScratch.sweepOrphans(temporary: temporary, previewCaches: [cache],
                                       defaultPreviewCache: cache, defaults: defaults)
            sweeps += 1
        }

        XCTAssertGreaterThan(sweeps, 0, "the sweep ran while the preview was being written")
        XCTAssertTrue(scratchSeen, "and the preview's scratch was there for it to take")
        XCTAssertEqual(previews().count, 1)
        XCTAssertNotNil(playable.reels[0].sound?.filePath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.appendingPathComponent("prep-DEAD").path),
                       "what an interrupted preview left still goes")
    }

    func testAPlainCompositionIsHandedBackUntouched() throws {
        let composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "CPL",
                                         reels: [DCPReel(sound: DCPAssetRef(kind: .sound, editRateNum: 25,
                                                                           intrinsicDuration: 4, duration: 4))])
        XCTAssertEqual(try DCPSourcePreview.playable(composition, project: DCPProject(title: "x"), cache: cache),
                       composition)
        XCTAssertEqual(previews(), [])
    }
}
