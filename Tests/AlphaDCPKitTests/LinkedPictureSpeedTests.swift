import XCTest
import AVFoundation
import AlphaSubDCPPlayback
import AlphaSubJ2K
import AlphaDCPKit

/// How fast a linked video's picture can be produced for playback: a 1080p
/// ProRes 422 HQ movie read and converted in order. Measured in a release build
/// (`ALPHADCP_LINKED_SPEED=1 swift test -c release -Xswiftc -enable-testing
/// --filter LinkedPictureSpeedTests`); a debug build is several times slower
/// and says nothing about the app.
final class LinkedPictureSpeedTests: XCTestCase {

    func testFramesPerSecondAt1080p() async throws {
        try await timeLinkedPlayback(codec: .proRes422HQ, width: 1920, height: 1080, aspect: .flat, label: "1080p ProRes 422 HQ")
    }

    /// A feature master: 4096x1716 ProRes 4444 XQ, scope.
    func testFramesPerSecondAt4KScope4444XQ() async throws {
        // No named constant for 4444 XQ: its codec type is "ap4x".
        try await timeLinkedPlayback(codec: AVVideoCodecType(rawValue: "ap4x"), width: 4096, height: 1716, aspect: .scope, label: "4096x1716 ProRes 4444 XQ")
    }

    private func timeLinkedPlayback(codec: AVVideoCodecType, width: Int, height: Int,
                                    aspect: DCIAspect, label: String) async throws {
        guard ProcessInfo.processInfo.environment["ALPHADCP_LINKED_SPEED"] != nil else {
            throw XCTSkip("Set ALPHADCP_LINKED_SPEED=1 in a release build.")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LinkedSpeed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("hd.mov")
        let frames = 96

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<frames {
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            let base = CVPixelBufferGetBaseAddress(pixels)!.assumingMemoryBound(to: UInt8.self)
            let row = CVPixelBufferGetBytesPerRow(pixels)
            for y in 0..<height { for x in 0..<width {   // a moving gradient, not flat
                let p = base + y * row + x * 4
                p[0] = UInt8((x + frame * 8) & 255); p[1] = UInt8(y & 255); p[2] = UInt8((x ^ y) & 255); p[3] = 255
            } }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            while !input.isReadyForMoreMediaData { usleep(1000) }
            adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 24))
        }
        input.markAsFinished()
        await writer.finishWriting()

        let source = DCPPictureSource(name: label, path: url.path, sourceWidth: width, sourceHeight: height,
                                      sourceFrameRate: 24, durationSeconds: Double(frames) / 24,
                                      container: .k2, aspect: aspect, colorSpace: .rec709,
                                      adaptation: .bradford, rateHandling: .conform, crop: nil)
        let provider = try DCPLinkedPictureProvider(source: source, rate: 24)
        _ = try await provider.planarFrame(at: 0)
        let start = Date()
        for index in 1..<frames { _ = try await provider.planarFrame(at: index) }
        let fps = Double(frames - 1) / Date().timeIntervalSince(start)
        print("LINKED SPEED provider: \(String(format: "%.1f", fps)) fps (\(label) → 2K X'Y'Z')")

        // Through the whole player: provider, colour back to the display, cache.
        let player = try DCPFrameSource(segments: [.init(provider: try DCPLinkedPictureProvider(source: source, rate: 24))])
        let playerStart = Date()
        for index in 0..<frames { _ = try await player.frame(at: index) }
        let playerFPS = Double(frames) / Date().timeIntervalSince(playerStart)
        print("LINKED SPEED player: \(String(format: "%.1f", playerFPS)) fps (\(label))")
    }
}
