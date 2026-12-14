import XCTest
import AVFoundation
import AlphaSubDCPNaming
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// The drawn film, encoded as a movie and linked into a two-reel composition:
/// detection reads it through CompositionPictureReader exactly as it reads a
/// linked master — ProRes in short bursts, H.264 in one pass.
final class CreditsLinkedVideoTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CreditsLinkedVideoTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testProResIsReadInBurstsAndFindsTheCredits() async throws {
        try await detect(codec: .proRes422, expectIntraOnly: true)
    }

    func testH264IsReadInOnePassAndFindsTheCredits() async throws {
        try await detect(codec: .h264, expectIntraOnly: false)
    }

    private func detect(codec: AVVideoCodecType, expectIntraOnly: Bool) async throws {
        let film = SyntheticFilm()
        let url = try writeMovie(film, codec: codec)
        let source = DCPPictureSource(name: "Film", path: url.path,
                                      sourceWidth: SyntheticFilm.width, sourceHeight: SyntheticFilm.height,
                                      sourceFrameRate: 24, durationSeconds: Double(SyntheticFilm.total) / 24,
                                      container: .k2, aspect: .flat, colorSpace: .rec709, adaptation: .bradford,
                                      rateHandling: .conform, crop: nil)
        var entry = 0
        let reels = SyntheticFilm.reels.map { duration -> DCPReel in
            var ref = source.assetRef(editRateNum: 24, editRateDen: 1, reelDuration: duration)
            ref.entryPoint = entry
            ref.duration = duration
            entry += duration
            return DCPReel(picture: ref)
        }
        let composition = DCPComposition(standard: .smpte, title: "Film", reels: reels)

        let reader = CompositionPictureReader(composition: composition, pictureSources: [source], contentKeys: [:])
        XCTAssertTrue(reader.notes.isEmpty, "\(reader.notes)")
        XCTAssertEqual(try LinkedLumaReader(source: source, rate: 24, targetWidth: 1024).intraOnly, expectIntraOnly)

        let analyzer = CreditsAnalyzer(source: reader, textFinder: BrightLineTextFinder(),
                                       reelDurations: SyntheticFilm.reels, fps: 24)
        let result = try await analyzer.run(CreditsDetectionRequest(options: [.endCreditStarts, .endCreditEnds]))
        let byLabel = Dictionary(uniqueKeysWithValues: result.proposals.map { ($0.label, $0.compositionFrame) })

        // A codec is allowed a frame of slack either side of the drawn edge.
        for (label, expected) in [(DCPMarkerLabel.ffec, SyntheticFilm.cardA.lowerBound),
                                  (.ffmc, SyntheticFilm.roll.lowerBound),
                                  (.lfec, SyntheticFilm.cardB.upperBound - 1),
                                  (.lfmc, SyntheticFilm.roll.upperBound - 1)] {
            let found = try XCTUnwrap(byLabel[label], "\(label) not proposed")
            XCTAssertLessThanOrEqual(abs(found - expected), 2, "\(label): \(found), drawn at \(expected)")
        }
    }

    /// Each drawn plane as grey BGRA, gamma-encoded the way video is, so the
    /// reader's BT.1886 conversion brings back the drawn light.
    private func writeMovie(_ film: SyntheticFilm, codec: AVVideoCodecType) throws -> URL {
        let w = SyntheticFilm.width, h = SyntheticFilm.height
        let url = dir.appendingPathComponent(codec == .h264 ? "film.mp4" : "film.mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: codec == .h264 ? .mp4 : .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec, AVVideoWidthKey: w, AVVideoHeightKey: h,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting(), "\(writer.error?.localizedDescription ?? "")")
        writer.startSession(atSourceTime: .zero)
        let encode = (0..<256).map { UInt8((powf(Float($0) / 255, 1 / 2.4) * 255).rounded()) }
        for frame in 0..<SyntheticFilm.total {
            let plane = film.plane(frame)
            let pool = try XCTUnwrap(adaptor.pixelBufferPool)
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            let base = CVPixelBufferGetBaseAddress(pixels)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(pixels)
            for y in 0..<h {
                for x in 0..<w {
                    let v = encode[min(255, max(0, Int((plane[x, y] * 255).rounded())))]
                    let p = base + y * stride + x * 4
                    p[0] = v; p[1] = v; p[2] = v; p[3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            while !input.isReadyForMoreMediaData { usleep(1000) }
            adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 24))
        }
        input.markAsFinished()
        let done = expectation(description: "write")
        writer.finishWriting { done.fulfill() }
        wait(for: [done], timeout: 120)
        XCTAssertEqual(writer.status, .completed, "\(writer.error?.localizedDescription ?? "")")
        return url
    }
}
