import XCTest
import CoreVideo
@testable import AlphaDCPApp
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubDCPPlayback

/// How long "Play this CPL" takes to put a picture up and to have its sound in
/// the transport, for a feature-length composition (GitHub issue
/// cobaltfilms/AlphaDCP#3). A benchmark: opt in with `ALPHASUB_PERF_TESTS=1`,
/// and point `ALPHADCP_SAMPLES` at a folder holding `demo-dcp/film/<package>`.
///
/// No feature is in any repository, so one is assembled: the demo package's
/// picture reels repeated to 75 minutes, each with six channels of silence of
/// its own length — ffmpeg spends the same on silent PCM as on any other.
@MainActor
final class PlayThisCPLTimingTests: XCTestCase {

    func testFeatureLengthFirstPictureAndSound() async throws {
        guard ProcessInfo.processInfo.environment["ALPHASUB_PERF_TESTS"] == "1" else {
            throw XCTSkip("Benchmark. Run with ALPHASUB_PERF_TESTS=1 on an idle machine.")
        }
        try await run(minutes: 75, checkNotice: false)
    }

    /// Not a benchmark: over a picture that is up, the viewer says the sound
    /// is being read for as long as it is, and Play is refused meanwhile.
    func testTheSoundNoteLastsAsLongAsTheExtraction() async throws {
        try await run(minutes: 10, checkNotice: true)
    }

    private func run(minutes: Int, checkNotice: Bool) async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ALPHADCP_SAMPLES"] ?? "/var/empty")
            .appendingPathComponent("demo-dcp/film")
        let package = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil))?
            .first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("ASSETMAP.xml").path) }
        guard let package else { throw XCTSkip("no demo package under ALPHADCP_SAMPLES/demo-dcp/film") }
        let demo = try DCPPackageReader.read(packageURL: package).composition
        let pictures = demo.reels.compactMap(\.picture)
        guard !pictures.isEmpty else { throw XCTSkip("demo package has no picture") }

        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("play-timing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        var silence: [Int: String] = [:]
        var reels: [DCPReel] = []
        var frames = 0
        while frames < minutes * 60 * 24 {
            let picture = pictures[reels.count % pictures.count]
            if silence[picture.duration] == nil {
                let url = scratch.appendingPathComponent("sound-\(picture.duration).mxf")
                _ = try SMPTEMXFWriter.writeSilence(channels: 6, editRateNum: 24,
                                                    durationFrames: picture.duration,
                                                    interOpLabels: false, assetUUID: UUID(), to: url)
                silence[picture.duration] = url.path
            }
            reels.append(DCPReel(picture: picture,
                                 sound: DCPAssetRef(kind: .sound, editRateNum: 24,
                                                    intrinsicDuration: picture.duration,
                                                    duration: picture.duration,
                                                    filePath: silence[picture.duration])))
            frames += picture.duration
        }
        let composition = DCPComposition(standard: .smpte, title: "timing", reels: reels)
        defer { try? FileManager.default.removeItem(at: DCPMediaExtractor.cacheDirectory(for: composition)) }

        let model = AlphaDCPModel()
        defer { model.stopDCPPlayback() }
        let firstFrame = FirstFrame()
        let start = DispatchTime.now().uptimeNanoseconds
        func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6 }

        model.startDCPPlayback(composition: composition, contentKeys: [:])
        if checkNotice {
            while model.dcpPicture == nil, elapsed() < 60_000 { try await Task.sleep(nanoseconds: 2_000_000) }
            XCTAssertTrue(model.isSoundPending, "the picture should be up before the sound")
            // The sound's width is probed before it is known not to be cached.
            while !model.isWaitingForSound, model.isSoundPending { try await Task.sleep(nanoseconds: 2_000_000) }
            XCTAssertTrue(model.showsSoundReadingNotice)
            model.togglePlayPause()
            XCTAssertEqual(model.playbackEngine.direction, .paused)
            while model.isSoundPending, elapsed() < 60_000 {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTAssertFalse(model.showsSoundReadingNotice)
            XCTAssertNotNil(model.referenceMediaURL)
            return
        }
        var pictureMs: Double?, soundMs: Double?
        while elapsed() < 120_000, pictureMs == nil || soundMs == nil || firstFrame.ms == nil {
            if pictureMs == nil, let player = model.dcpPicture {
                pictureMs = elapsed()
                player.setFrameObserver({ _ in firstFrame.note(start) }, for: "timing")
            }
            if soundMs == nil, model.referenceMediaURL != nil { soundMs = elapsed() }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        print(String(format: "[play-this-cpl] %d reels, %.0f min: picture attached %.0f ms, first frame %.0f ms, sound in transport %.0f ms",
                     reels.count, Double(frames) / 24 / 60,
                     pictureMs ?? -1, firstFrame.ms ?? -1, soundMs ?? -1))
        XCTAssertNotNil(pictureMs)
        XCTAssertNotNil(soundMs)
    }

    final class FirstFrame: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Double?
        var ms: Double? { lock.withLock { value } }
        func note(_ start: UInt64) {
            lock.withLock {
                if value == nil { value = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6 }
            }
        }
    }
}
