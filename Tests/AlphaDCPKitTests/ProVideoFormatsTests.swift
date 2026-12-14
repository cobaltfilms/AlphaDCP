import XCTest
import AVFoundation
@testable import AlphaDCPKit

/// Create Picture from Video failed on a DNxHR master QuickTime played:
/// Apple's Pro Video Formats decoders are loaded only into apps that
/// register them, and AlphaDCP did not.
final class ProVideoFormatsTests: XCTestCase {

    /// `ALPHADCP_PRO_CODEC_SAMPLE=/path/to/dnxhr.mov swift test --filter ProVideoFormatsTests`
    /// — a file AVFoundation decodes only with the package registered.
    func testADNxHRMasterDecodesOnceRegistered() async throws {
        guard let path = ProcessInfo.processInfo.environment["ALPHADCP_PRO_CODEC_SAMPLE"] else {
            throw XCTSkip("set ALPHADCP_PRO_CODEC_SAMPLE to a DNxHD/DNxHR .mov")
        }
        ProVideoFormats.register()
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var frames = 0
        while output.copyNextSampleBuffer() != nil { frames += 1 }
        XCTAssertEqual(reader.status, .completed, reader.error?.localizedDescription ?? "")
        XCTAssertGreaterThan(frames, 0)
    }

    func testRegisteringTwiceIsHarmless() {
        ProVideoFormats.register()
        ProVideoFormats.register()
    }
}
