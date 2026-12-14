import XCTest
import AlphaSubCore
import AlphaSubFormats
import AlphaSubDCPNaming
import AlphaDCPValidation
import AlphaSubDCPRead
import AlphaSubDCPWrite

// MARK: - A package whose sound is the routing
//
// `RoutedSoundWriterTests` proves the MXF writer puts each source where it was
// told. This proves the same thing through a whole package: the reels, the
// hashes, the CPL's MainSoundConfiguration and the essence all describing one
// layout, because that is where they used to disagree — the CPL followed the
// routing and the package contained silence.

final class RoutedAudioPackageTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        registerAllFormats()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("routed-pkg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    /// A ramp: sample n carries the value n, so the first sample of any reel
    /// says exactly where in the mix that reel began.
    private func makeRamp(_ name: String, channels: Int, frames: Int) throws -> URL {
        let url = dir.appendingPathComponent(name)
        var bytes = [UInt8]()
        func append(_ s: String) { bytes.append(contentsOf: Array(s.utf8)) }
        func u32(_ v: Int) { for i in 0..<4 { bytes.append(UInt8((v >> (8 * i)) & 0xFF)) } }
        func u16(_ v: Int) { for i in 0..<2 { bytes.append(UInt8((v >> (8 * i)) & 0xFF)) } }
        let blockAlign = channels * 3
        append("RIFF"); u32(36 + frames * blockAlign); append("WAVE")
        append("fmt "); u32(16); u16(1); u16(channels); u32(48000)
        u32(48000 * blockAlign); u16(blockAlign); u16(24)
        append("data"); u32(frames * blockAlign)
        for n in 0..<frames {
            for channel in 0..<channels {
                // Channel c of sample n carries n + c * 0x10000: the sample
                // index and the channel index are both readable from it.
                let value = n + channel * 0x10000
                for i in 0..<3 { bytes.append(UInt8((value >> (8 * i)) & 0xFF)) }
            }
        }
        try Data(bytes).write(to: url)
        return url
    }

    private func track() -> Track {
        var t = Track(name: "EN", language: LanguageCode("en"))
        t.frameRate = .fps24
        t.subtitles = [Subtitle(startTime: Timecode.fromSeconds(0.5, frameRate: .fps24),
                                endTime: Timecode.fromSeconds(1, frameRate: .fps24),
                                textBlocks: [TextBlock(plainText: "Hello")])]
        return t
    }

    private func request(routed: [SMPTEMXFWriter.RoutedChannel],
                         reels: Int, reelFrames: Int) -> DCPPackageWriter.Request {
        var picture = DCPAssetRef(kind: .picture, editRateNum: 24,
                                  intrinsicDuration: reelFrames, duration: reelFrames)
        picture.frameRateRaw = "24 1"
        picture.aspectRaw = "2048 858"
        var composition = DCPComposition(standard: .smpte, title: "OV",
                                         editRateNum: 24, editRateDen: 1)
        composition.reels = (0..<reels).map { _ in DCPReel(picture: picture) }

        var r = DCPPackageWriter.Request(
            packageName: "Routed_OV", standard: .smpte,
            sourceComposition: composition,
            mediaMode: .reference,
            versions: [DCPPackageWriter.SubtitleVersion(
                cplName: "Routed_OV",
                reels: (0..<reels).map { _ in DCPPackageWriter.ReelSubtitles(track: track()) })],
            frameRate: .fps24,
            metadata: DCPPackageWriter.CompositionMetadata(
                fullContentTitle: "T", mainSoundConfig: "51/L,R,C,LFE,Ls,Rs",
                pictureWidth: 2048, pictureHeight: 858))
        r.profile = .smpte422
        r.routedAudio = routed
        r.mcaConfig = "51(L,R,C,LFE,Ls,Rs)"
        r.soundChannelConfig = .mca
        return r
    }

    private func soundMXFs(in packageURL: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(atPath: packageURL.path)
            .filter { $0.hasSuffix("_audio.mxf") }
            .sorted()
            .map { packageURL.appendingPathComponent($0) }
    }

    // MARK: One reel

    func testTheRoutedSourcesAreTheEssenceOfThePackage() throws {
        let source = try makeRamp("mix51.wav", channels: 6, frames: 4000)
        let routed = (1...6).map {
            SMPTEMXFWriter.RoutedChannel(sourcePath: source.path, channelInFile: $0)
        }
        let result = try DCPPackageWriter.write(request(routed: routed, reels: 1, reelFrames: 2),
                                                into: dir)

        let sounds = try soundMXFs(in: result.packageURL)
        XCTAssertEqual(sounds.count, 1)
        let layout = try XCTUnwrap(SMPTEMXFWriter.probePCM(sounds[0]))
        XCTAssertEqual(layout.channelCount, 6)
        XCTAssertEqual(layout.bitsPerSample, 24)

        let frame = try SMPTEMXFWriter.readPCMFrame(sounds[0])
        for channel in 0..<6 {
            XCTAssertEqual(frame[channel][0], Int32(channel * 0x10000),
                           "container channel \(channel + 1) carries source channel \(channel + 1)")
        }
        XCTAssertFalse(frame.allSatisfy { $0.allSatisfy { $0 == 0 } },
                       "the package used to ship silence here")
    }

    /// The CPL and the essence describe one layout. They are derived
    /// separately — the metadata string and the routed channel list — and this
    /// is the assertion that keeps them honest.
    func testTheCPLDescribesTheEssenceItShips() throws {
        let source = try makeRamp("mix51.wav", channels: 6, frames: 4000)
        let routed = (1...6).map {
            SMPTEMXFWriter.RoutedChannel(sourcePath: source.path, channelInFile: $0)
        }
        let result = try DCPPackageWriter.write(request(routed: routed, reels: 1, reelFrames: 2),
                                                into: dir)

        let files = try FileManager.default.contentsOfDirectory(atPath: result.packageURL.path)
        let cplName = try XCTUnwrap(files.first { $0.hasSuffix("_CPL.xml") })
        let xml = try String(contentsOf: result.packageURL.appendingPathComponent(cplName),
                             encoding: .utf8)

        XCTAssertTrue(xml.contains("<meta:MainSoundConfiguration>51/L,R,C,LFE,Ls,Rs</meta:MainSoundConfiguration>"),
                      xml)
        let stated = DCPSoundConfiguration.channelCount("51/L,R,C,LFE,Ls,Rs")
        let actual = SMPTEMXFWriter.probePCM(try soundMXFs(in: result.packageURL)[0])?.channelCount
        XCTAssertEqual(stated, actual, "the CPL claims a layout the essence must have")
        XCTAssertTrue(xml.contains("MCASubDescriptors"),
                      "labels were attached, so RDD 52 §8.6.4 wants them mirrored\n\(xml)")
    }

    // MARK: Reels

    /// The reels are consecutive spans of one mix. Reel 2 starting at zero
    /// again would replay the opening under the second reel's picture — a
    /// failure nobody sees until the cinema.
    func testEachReelStartsWhereTheLastOneEnded() throws {
        let source = try makeRamp("long.wav", channels: 2, frames: 20_000)
        let routed = (1...2).map {
            SMPTEMXFWriter.RoutedChannel(sourcePath: source.path, channelInFile: $0)
        }
        var r = request(routed: routed, reels: 2, reelFrames: 2)
        r.metadata?.mainSoundConfig = "20/L,R"
        r.mcaConfig = "L,R"
        let result = try DCPPackageWriter.write(r, into: dir)

        let sounds = try soundMXFs(in: result.packageURL)
        XCTAssertEqual(sounds.count, 2, "one sound MXF per reel")

        // Reels are identified by the annotation, not by filename order: the
        // names are UUIDs.
        var starts: [Int32] = []
        for url in sounds {
            starts.append(try SMPTEMXFWriter.readPCMFrame(url)[0][0])
        }
        XCTAssertEqual(Set(starts), [0, 4000],
                       "reel 1 starts at sample 0, reel 2 at 2 edit units × 2000")
    }

    // MARK: The app's own verdict

    /// The strongest statement available about a package we just wrote: the
    /// engine that judges other vendors' work has nothing to say about its
    /// sound. `SoundRules` is exactly the set that catches a CPL claiming a
    /// layout its essence does not have — which is what this package used to
    /// ship, every time, with silence behind a 5.1 declaration.
    func testTheAppsOwnValidatorFindsNothingWrongWithTheSound() throws {
        let source = try makeRamp("mix51.wav", channels: 6, frames: 4000)
        let routed = (1...6).map {
            SMPTEMXFWriter.RoutedChannel(sourcePath: source.path, channelInFile: $0)
        }
        let result = try DCPPackageWriter.write(request(routed: routed, reels: 1, reelFrames: 2),
                                                into: dir)

        let report = ValidationEngine.validate(packageURL: result.packageURL)
        let sound = report.findings.filter { $0.ruleID.contains("SOUND") }
        XCTAssertTrue(sound.isEmpty,
                      "sound findings: " + sound.map { "\($0.ruleID): \($0.message)" }
                        .joined(separator: "\n"))
    }

    // MARK: Conformance of the sources

    /// A 44.1 kHz source is converted rather than refused — it is a normal
    /// deliverable, and the alternative is telling the operator to go and run
    /// ffmpeg themselves.
    func testANonConformingSourceIsConvertedOnTheWayIn() throws {
        guard let ffmpeg = FFTool.ffmpeg else { throw XCTSkip("no ffmpeg available") }
        _ = ffmpeg

        // 44.1 kHz, 16-bit — nothing the writer accepts as-is.
        let url = dir.appendingPathComponent("reference.wav")
        var bytes = [UInt8]()
        func append(_ s: String) { bytes.append(contentsOf: Array(s.utf8)) }
        func u32(_ v: Int) { for i in 0..<4 { bytes.append(UInt8((v >> (8 * i)) & 0xFF)) } }
        func u16(_ v: Int) { for i in 0..<2 { bytes.append(UInt8((v >> (8 * i)) & 0xFF)) } }
        let frames = 44_100
        append("RIFF"); u32(36 + frames * 4); append("WAVE")
        append("fmt "); u32(16); u16(1); u16(2); u32(44100); u32(44100 * 4); u16(4); u16(16)
        append("data"); u32(frames * 4)
        for _ in 0..<frames {
            bytes.append(contentsOf: [0x00, 0x40])   // L
            bytes.append(contentsOf: [0x00, 0xC0])   // R
        }
        try Data(bytes).write(to: url)

        XCTAssertEqual(RoutedSourcePrep.probe(url)?.isWritableAsIs, false,
                       "the fixture is meant to need conversion")

        let routed = (1...2).map {
            SMPTEMXFWriter.RoutedChannel(sourcePath: url.path, channelInFile: $0)
        }
        var r = request(routed: routed, reels: 1, reelFrames: 2)
        r.metadata?.mainSoundConfig = "20/L,R"
        r.mcaConfig = "L,R"
        let result = try DCPPackageWriter.write(r, into: dir)

        let sounds = try soundMXFs(in: result.packageURL)
        let layout = try XCTUnwrap(SMPTEMXFWriter.probePCM(sounds[0]))
        XCTAssertEqual(layout.sampleRateHz, 48000, "the package is 48 kHz whatever came in")
        XCTAssertEqual(layout.bitsPerSample, 24)

        let frame = try SMPTEMXFWriter.readPCMFrame(sounds[0])
        XCTAssertGreaterThan(frame[0][100], 0, "left is the positive tone")
        XCTAssertLessThan(frame[1][100], 0, "right is the negative one — not swapped")
    }
}
