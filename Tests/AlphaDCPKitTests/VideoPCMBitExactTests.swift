import XCTest
import AVFoundation
@testable import AlphaDCPKit

/// A video's 24-bit PCM is read out bit for bit: the WAVs it goes through on
/// the way to the MXF are a container change, not a re-encode (2026-10-05).
final class VideoPCMBitExactTests: XCTestCase {
    func testTwentyFourBitPCMSurvivesTheReadOut() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pcm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let channels = 6, samples = 48000
        // Random 24-bit samples, little-endian, interleaved.
        var rng = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: samples * channels * 3)
        for i in 0..<bytes.count { bytes[i] = UInt8.random(in: 0...255, using: &rng) }

        let url = dir.appendingPathComponent("pcm.mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: channels, AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size),
        ])
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: UInt32(3 * channels), mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(3 * channels), mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 24, mReserved: 0)
        var desc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
                                       magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                       formatDescriptionOut: &desc)
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes.count,
                                           blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                           dataLength: bytes.count, flags: kCMBlockBufferAssureMemoryNowFlag,
                                           blockBufferOut: &block)
        CMBlockBufferReplaceDataBytes(with: bytes, blockBuffer: block!, offsetIntoDestination: 0, dataLength: bytes.count)
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block!, formatDescription: desc!, sampleCount: samples,
            presentationTimeStamp: .zero, packetDescriptions: nil, sampleBufferOut: &sample)
        while !input.isReadyForMoreMediaData { usleep(1000) }
        XCTAssertTrue(input.append(sample!))
        input.markAsFinished()
        let done = expectation(description: "w")
        writer.finishWriting { done.fulfill() }
        wait(for: [done], timeout: 30)

        let wavs = try DCPVideoAudio.extractTrack(0, of: url, into: dir, prefix: "x")
        XCTAssertEqual(wavs.count, channels)
        var mismatches = 0
        for (c, wav) in wavs.enumerated() {
            let data = [UInt8](try Data(contentsOf: wav))
            XCTAssertEqual(data.count - 44, samples * 3, "channel \(c + 1) length")
            for s in 0..<min(samples, (data.count - 44) / 3) {
                for b in 0..<3 where data[44 + s * 3 + b] != bytes[(s * channels + c) * 3 + b] {
                    mismatches += 1
                }
            }
        }
        XCTAssertEqual(mismatches, 0)
    }
}
