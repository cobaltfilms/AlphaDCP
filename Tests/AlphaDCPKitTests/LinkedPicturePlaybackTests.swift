import XCTest
import AVFoundation
import AlphaSubJ2K
import AlphaSubColor
import AlphaSubDCPPlayback
@testable import AlphaDCPKit

/// A linked video plays before the DCP is exported: its frames are read from
/// the movie and converted as the export would, in order, after a jump, and
/// backwards.
final class LinkedPicturePlaybackTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LinkedPicturePlaybackTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// A ProRes movie whose frame N is flat grey at level `4 + N * 4` (0–255),
    /// so a frame's planes say which frame it is.
    private func makeCountingMovie(frames: Int, fps: Int) throws -> URL {
        let url = dir.appendingPathComponent("counting.mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.proRes422, AVVideoWidthKey: 320, AVVideoHeightKey: 180,
        ])
        video.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 180,
        ])
        writer.add(video)
        XCTAssertTrue(writer.startWriting(), "\(writer.error?.localizedDescription ?? "")")
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<frames {
            let pool = try XCTUnwrap(adaptor.pixelBufferPool)
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            memset(CVPixelBufferGetBaseAddress(pixels), Int32(Self.level(frame)), CVPixelBufferGetDataSize(pixels))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            while !video.isReadyForMoreMediaData { usleep(1000) }
            adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps)))
        }
        video.markAsFinished()
        let done = expectation(description: "write")
        writer.finishWriting { done.fulfill() }
        wait(for: [done], timeout: 30)
        XCTAssertEqual(writer.status, .completed, "\(writer.error?.localizedDescription ?? "")")
        return url
    }

    static func level(_ frame: Int) -> Int { 4 + frame * 4 }

    private func source(_ url: URL, fps: Double, frames: Int,
                        rate: DCPPictureSource.RateHandling = .conform) -> DCPPictureSource {
        DCPPictureSource(name: "Counting", path: url.path, sourceWidth: 320, sourceHeight: 180,
                         sourceFrameRate: fps, durationSeconds: Double(frames) / fps,
                         container: .k2, aspect: .flat, colorSpace: .rec709, adaptation: .bradford,
                         rateHandling: rate, crop: nil)
    }

    /// The mean Y' of the picture's centre (the letterbox bars are black).
    private func centreY(_ frame: DCPPlanarFrame) -> Double {
        frame.planarData.withUnsafeBytes { raw -> Double in
            let samples = raw.bindMemory(to: UInt16.self)
            let plane = frame.width * frame.height
            let y0 = frame.height / 2, x0 = frame.width / 2
            var total = 0.0
            for dy in -8..<8 { for dx in -8..<8 {
                total += Double(UInt16(littleEndian: samples[plane + (y0 + dy) * frame.width + x0 + dx]))
            } }
            return total / 256
        }
    }

    /// The frame whose conversion `frame` matches, from a table of each frame's
    /// level read in order.
    private func identify(_ frame: DCPPlanarFrame, among table: [Double]) -> Int {
        let y = centreY(frame)
        return table.indices.min { abs(table[$0] - y) < abs(table[$1] - y) }!
    }

    func testFramesArriveInOrderAfterAJumpAndBackwards() async throws {
        let url = try makeCountingMovie(frames: 60, fps: 24)
        let provider = try DCPLinkedPictureProvider(source: source(url, fps: 24, frames: 60), rate: 24)
        XCTAssertEqual(provider.frameCount, 60)

        var table: [Double] = []
        for index in 0..<60 { table.append(centreY(try await provider.planarFrame(at: index))) }
        for index in 1..<60 {
            XCTAssertGreaterThan(table[index], table[index - 1], "frame \(index) isn't brighter than the last")
        }

        // A fresh provider, asked out of order: every answer is the frame asked for.
        let fresh = try DCPLinkedPictureProvider(source: source(url, fps: 24, frames: 60), rate: 24)
        for index in [0, 1, 3, 2, 50, 51, 10, 9, 59, 30, 31, 32] {
            let frame = try await fresh.planarFrame(at: index)
            XCTAssertEqual(identify(frame, among: table), index, "asked for \(index)")
        }
    }

    func testThePictureIsTheExportsConversion() async throws {
        let url = try makeCountingMovie(frames: 4, fps: 24)
        let provider = try DCPLinkedPictureProvider(source: source(url, fps: 24, frames: 4), rate: 24)
        let played = try await provider.planarFrame(at: 2)
        XCTAssertEqual(played.width, 1998)   // flat in a 2K container
        XCTAssertEqual(played.height, 1080)
        XCTAssertEqual(played.precision, 12)

        // What the transcoder encodes for that frame, before compression.
        let asset = AVURLAsset(url: url)
        let reader = try AVAssetReader(asset: asset)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBALE,
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var sample: CMSampleBuffer?
        for _ in 0...2 { sample = output.copyNextSampleBuffer() }
        let buffer = try XCTUnwrap(sample.flatMap(CMSampleBufferGetImageBuffer))
        let profile = DCIProfile(container: .k2, aspect: .flat, frameRate: .fps24)
        let exported = try DCDMFrameConverter(profile: profile, sourceSpace: .rec709,
                                              adaptation: .bradford).planarFrame(from: buffer)
        XCTAssertEqual(played.planarData, exported)
    }

    func testResamplingShowsTheFrameOnScreenAtThatMoment() async throws {
        // 30 fps played in a 24 fps composition: output frame 4 is at 1/6 s,
        // source frame 5.
        let url = try makeCountingMovie(frames: 30, fps: 30)
        let provider = try DCPLinkedPictureProvider(source: source(url, fps: 30, frames: 30, rate: .resample),
                                                    rate: 24)
        XCTAssertEqual(provider.sourceFrame(for: 4), 5)
        XCTAssertEqual(provider.sourceFrame(for: 23), 28)

        let conforming = try DCPLinkedPictureProvider(source: source(url, fps: 30, frames: 30), rate: 24)
        var table: [Double] = []
        for index in 0..<30 { table.append(centreY(try await conforming.planarFrame(at: index))) }
        let frame = try await provider.planarFrame(at: 4)
        XCTAssertEqual(identify(frame, among: table), 5)
    }

    func testAFrameSourcePlaysTheReelWindow() async throws {
        let url = try makeCountingMovie(frames: 40, fps: 24)
        let provider = try DCPLinkedPictureProvider(source: source(url, fps: 24, frames: 40), rate: 24)
        let player = try DCPFrameSource(segments: [.init(provider: provider, entryPoint: 10, duration: 20)])
        let count = await player.frameCount
        let available = await player.isAvailable
        XCTAssertEqual(count, 20)
        XCTAssertTrue(available, "a linked video needs no JPEG 2000 decoder")
        let frame = try await player.frame(at: 0)
        XCTAssertEqual(frame.width, 1998)
    }

    func testAnOfflineMasterSaysSoAndWhere() {
        let missing = dir.appendingPathComponent("Unmounted/Master.mov")
        XCTAssertThrowsError(try DCPLinkedPictureProvider(source: source(missing, fps: 24, frames: 1), rate: 24)) {
            XCTAssertTrue($0.localizedDescription.contains("offline"), $0.localizedDescription)
            XCTAssertTrue($0.localizedDescription.contains(missing.path))
        }
    }

    func testANonDCIRateIsRefusedByName() {
        XCTAssertThrowsError(try DCPLinkedPictureProvider(source: source(dir.appendingPathComponent("x.mov"),
                                                                         fps: 24, frames: 1), rate: 23)) {
            XCTAssertTrue($0.localizedDescription.contains("Counting"))
        }
    }
}
