import XCTest
import AlphaSubDCPRead
import AlphaSubDCPNaming
import AlphaSubDCPWrite
@testable import AlphaDCPKit

/// Sound linked into the composition and written as a sound track file per
/// reel at export. The case that drove it (2026-09-10): reel 1 is a short
/// opening with its own stems, reel 2 the feature with another mix — each
/// source must reach its own reel and no other.
final class SoundSourceTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SoundSourceTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// A real 48 kHz / 24-bit PCM WAV of `frames` edit units at 25 fps.
    private func makeWAV(_ name: String, channels: Int, frames: Int) -> String {
        let samples = frames * 1920
        let dataSize = samples * channels * 3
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

    private func source(_ name: String, channels: Int, frames: Int) throws -> DCPSoundSource {
        let path = makeWAV(name, channels: channels, frames: frames)
        let probe = try XCTUnwrap(DCPWAVProbe.probe(URL(fileURLWithPath: path)))
        let routing = DCPAudioRouting().adding(sourceAt: path, channelCount: channels,
                                               profile: .smpte422, bitDepth: probe.bitsPerSample,
                                               sampleRateHz: probe.sampleRateHz,
                                               durationSeconds: probe.durationSeconds)
        return try XCTUnwrap(DCPSoundSource(routing: routing))
    }

    /// Reel 1: 4 frames, reel 2: 6 frames, both with picture, at 25 fps.
    private func makeStore() -> (DCPProjectStore, UUID) {
        let reels = [4, 6].map { d in
            DCPReel(picture: DCPAssetRef(kind: .picture, editRateNum: 25, intrinsicDuration: d, duration: d))
        }
        var composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "CPL", reels: reels)
        composition.editRateNum = 25
        var project = DCPProject(title: "Film", compositions: [composition])
        project.profile = .smpte422
        return (DCPProjectStore(project: project), composition.uuid)
    }

    // MARK: Placing

    func testASourceGoesOnTheReelItIsPutOnAndNoOther() throws {
        let (store, cpl) = makeStore()
        let opening = store.addSoundSource(try source("BOB0_51.wav", channels: 6, frames: 4))
        XCTAssertTrue(store.placeSoundSource(opening, onReel: 0, of: cpl))
        let reels = store.project.compositions[0].reels
        XCTAssertEqual(reels[0].soundSourceID, opening)
        XCTAssertEqual(reels[0].sound?.duration, 4)
        XCTAssertEqual(reels[0].sound?.editRateNum, 25)
        XCTAssertNil(reels[0].sound?.filePath, "linked, not converted")
        XCTAssertNil(reels[1].sound, "reel 2 is left alone")
    }

    func testAPlacedSourceIsWindowedToItsReel() throws {
        let (store, cpl) = makeStore()
        let long = store.addSoundSource(try source("feature.wav", channels: 2, frames: 10))
        store.placeSoundSource(long, onReel: 1, of: cpl)
        let ref = try XCTUnwrap(store.project.compositions[0].reels[1].sound)
        XCTAssertEqual(ref.intrinsicDuration, 10)
        XCTAssertEqual(ref.duration, 6, "RDD 52 §8.2: one Duration per reel")
    }

    func testDraggingASourceOntoAReelPlacesIt() throws {
        let (store, cpl) = makeStore()
        let id = store.addSoundSource(try source("mix.wav", channels: 2, frames: 6))
        XCTAssertTrue(store.placeDraggedItem(id, onReel: 1, of: cpl))
        XCTAssertEqual(store.project.compositions[0].reels[1].soundSourceID, id)
    }

    func testRemovingASourceEmptiesTheSlotsThatNamedIt() throws {
        let (store, cpl) = makeStore()
        let id = store.addSoundSource(try source("mix.wav", channels: 2, frames: 6))
        store.placeSoundSource(id, onReel: 0, of: cpl)
        store.placeSoundSource(id, onReel: 1, of: cpl)
        store.removeSoundSource(id)
        XCTAssertNil(store.project.soundSources)
        XCTAssertTrue(store.project.compositions[0].reels.allSatisfy { $0.sound == nil })
    }

    func testSourcesSurviveSaveAndReopen() throws {
        let (store, _) = makeStore()
        store.addSoundSource(try source("mix.wav", channels: 2, frames: 6))
        let data = try JSONEncoder().encode(store.project)
        let reopened = try JSONDecoder().decode(DCPProject.self, from: data)
        XCTAssertEqual(reopened.soundSources, store.project.soundSources)
        let old = try JSONDecoder().decode(DCPProject.self,
                                           from: JSONEncoder().encode(DCPProject(title: "Old")))
        XCTAssertNil(old.soundSources, "a project from before sources still opens")
    }

    // MARK: Writing at export

    /// Two sources, two reels: each reel gets a track file for exactly its
    /// span — reel 2 starting two frames into its source — carrying the slot's
    /// own AssetUUID, and nothing else changes.
    func testEachReelIsWrittenFromItsOwnSourceForItsSpan() throws {
        let (store, cpl) = makeStore()
        let opening = store.addSoundSource(try source("BOB0.wav", channels: 6, frames: 4))
        let feature = store.addSoundSource(try source("feature.wav", channels: 6, frames: 10))
        store.placeSoundSource(opening, onReel: 0, of: cpl)
        store.placeSoundSource(feature, onReel: 1, of: cpl)
        var composition = store.project.compositions[0]
        composition.reels[1].sound?.entryPoint = 2
        let before = composition.reels.map { $0.sound?.uuid }

        XCTAssertTrue(DCPSourceMaterializer.needsMaterializing(composition))
        XCTAssertEqual(DCPSourceMaterializer.warnings(for: composition, in: store.project), [])
        let written = try DCPSourceMaterializer.materialize(
            composition, project: store.project, scratch: dir.appendingPathComponent("scratch"))

        XCTAssertFalse(DCPSourceMaterializer.needsMaterializing(written))
        for (index, frames) in [(0, 4), (1, 6)] {
            let ref = try XCTUnwrap(written.reels[index].sound)
            XCTAssertEqual(ref.uuid, before[index], "the CPL references the slot's own AssetUUID")
            XCTAssertEqual(ref.duration, frames)
            XCTAssertEqual(ref.intrinsicDuration, frames, "the file holds exactly the span")
            XCTAssertEqual(ref.entryPoint, 0)
            let path = try XCTUnwrap(ref.filePath)
            let layout = try XCTUnwrap(SMPTEMXFWriter.probePCM(URL(fileURLWithPath: path)))
            XCTAssertEqual(layout.channelCount, 6)
            XCTAssertEqual(layout.durationSeconds, Double(frames) / 25, accuracy: 0.001)
        }
        XCTAssertEqual(written.reels.map { $0.picture?.uuid }, composition.reels.map { $0.picture?.uuid })
    }

    /// Issue #53: a sound track file taken from an existing DCP, routed as
    /// the source of a reel whose picture is encoded, stopped the export with
    /// "could not be read as a WAV". It is unwrapped and routed like any WAV,
    /// each channel to its own slot, from its reel's span.
    func testASoundMXFFromADCPIsASourceLikeAWAV() throws {
        // 10 frames at 25 fps of a 6-channel mix, channel c at level (c+1)·0x10000.
        let samples = 10 * 1920
        var bytes = [UInt8]()
        func append(_ s: String) { bytes.append(contentsOf: s.utf8) }
        func u32(_ v: Int) { bytes.append(contentsOf: (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) }) }
        func u16(_ v: Int) { bytes.append(contentsOf: (0..<2).map { UInt8((v >> (8 * $0)) & 0xFF) }) }
        append("RIFF"); u32(36 + samples * 18); append("WAVE")
        append("fmt "); u32(16); u16(1); u16(6); u32(48000); u32(48000 * 18); u16(18); u16(24)
        append("data"); u32(samples * 18)
        for _ in 0..<samples {
            for c in 0..<6 { bytes.append(contentsOf: [0, 0, UInt8(c + 1)]) }
        }
        let wav = dir.appendingPathComponent("mix.wav")
        try Data(bytes).write(to: wav)
        let mxf = dir.appendingPathComponent("AUDIO_\(UUID().uuidString).mxf")
        try SMPTEMXFWriter.writeRoutedSound(
            channels: (1...6).map { SMPTEMXFWriter.RoutedChannel(sourcePath: wav.path, channelInFile: $0) },
            editRateNum: 25, durationFrames: 10, interOpLabels: false, assetUUID: UUID(), to: mxf)

        let layout = try XCTUnwrap(SMPTEMXFWriter.probePCM(mxf))
        let routing = DCPAudioRouting().adding(sourceAt: mxf.path, channelCount: layout.channelCount,
                                               profile: .smpte422, bitDepth: layout.bitsPerSample,
                                               sampleRateHz: layout.sampleRateHz,
                                               durationSeconds: layout.durationSeconds)
        let (store, cpl) = makeStore()
        let id = store.addSoundSource(try XCTUnwrap(DCPSoundSource(routing: routing)))
        store.placeSoundSource(id, onReel: 0, of: cpl)
        store.placeSoundSource(id, onReel: 1, of: cpl)
        var composition = store.project.compositions[0]
        composition.reels[1].sound?.entryPoint = 4

        let written = try DCPSourceMaterializer.materialize(
            composition, project: store.project, scratch: dir.appendingPathComponent("scratch"))
        for (index, frames) in [(0, 4), (1, 6)] {
            let path = try XCTUnwrap(written.reels[index].sound?.filePath)
            let out = URL(fileURLWithPath: path)
            let written = try XCTUnwrap(SMPTEMXFWriter.probePCM(out))
            XCTAssertEqual(written.durationSeconds, Double(frames) / 25, accuracy: 0.001)
            let frame = try SMPTEMXFWriter.readPCMFrame(out)
            for c in 0..<6 {
                XCTAssertEqual(frame[c][0], Int32((c + 1) << 16), "reel \(index + 1), channel \(c + 1)")
            }
        }
    }

    func testASpanPastTheEndOfItsSourceIsRefusedNotPadded() throws {
        let (store, cpl) = makeStore()
        let id = store.addSoundSource(try source("short.wav", channels: 2, frames: 6))
        store.placeSoundSource(id, onReel: 1, of: cpl)
        var composition = store.project.compositions[0]
        composition.reels[1].sound?.entryPoint = 3          // 3 + 6 > 6
        XCTAssertEqual(DCPSourceMaterializer.warnings(for: composition, in: store.project).count, 1)
        XCTAssertThrowsError(try DCPSourceMaterializer.materialize(
            composition, project: store.project, scratch: dir.appendingPathComponent("s"))) { error in
            guard case DCPSourceMaterializer.MaterializeError.sourceTooShort = error else {
                return XCTFail("expected sourceTooShort, got \(error)")
            }
        }
    }

    func testDifferentLayoutsOnDifferentReelsAreSaid() throws {
        let (store, cpl) = makeStore()
        store.placeSoundSource(store.addSoundSource(try source("a.wav", channels: 6, frames: 4)), onReel: 0, of: cpl)
        store.placeSoundSource(store.addSoundSource(try source("b.wav", channels: 2, frames: 6)), onReel: 1, of: cpl)
        let warnings = DCPSourceMaterializer.warnings(for: store.project.compositions[0], in: store.project)
        XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(warnings[0].contains("5.1") && warnings[0].contains("2.0"), warnings[0])
    }

    func testAVersionFileIsLeftAlone() throws {
        let (store, cpl) = makeStore()
        store.placeSoundSource(store.addSoundSource(try source("a.wav", channels: 2, frames: 4)), onReel: 0, of: cpl)
        var request = DCPPackageWriter.Request(packageName: "VF", contentKind: "feature", standard: .smpte,
                                               sourceComposition: store.project.compositions[0],
                                               mediaMode: .reference, versions: [], frameRate: .fps25)
        try DCPSourceMaterializer.materialize(request: &request, project: store.project,
                                              scratch: dir.appendingPathComponent("s"))
        XCTAssertEqual(request.sourceComposition?.reels[0].soundSourceID,
                       store.project.compositions[0].reels[0].soundSourceID)
    }
}
