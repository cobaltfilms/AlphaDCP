import XCTest
import AVFoundation
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubJ2K
import AlphaSubColor
@testable import AlphaDCPKit

/// A video linked into the composition: placed by the operator, encoded per
/// reel when the DCP is exported, and its own sound read out of it at export —
/// imported once, not once for the picture and again for the sound.
final class VideoSourceTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VideoSourceTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Fixtures

    /// A short ProRes movie of flat grey at `fps`, with one silent PCM audio
    /// track per entry of `audioTracks` (its channel count).
    private func makeMovie(frames: Int, fps: Int, audioTracks: [Int]) throws -> URL {
        let url = dir.appendingPathComponent("movie-\(UUID().uuidString).mov")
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
        var audioInputs: [AVAssetWriterInput] = []
        for channels in audioTracks {
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = channels == 1 ? kAudioChannelLayoutTag_Mono
                : (kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels))
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: channels, AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
                AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size),
            ])
            input.expectsMediaDataInRealTime = false
            writer.add(input)
            audioInputs.append(input)
        }
        XCTAssertTrue(writer.startWriting(), "\(writer.error?.localizedDescription ?? "")")
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<frames {
            let pool = try XCTUnwrap(adaptor.pixelBufferPool)
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            memset(CVPixelBufferGetBaseAddress(pixels), 128, CVPixelBufferGetDataSize(pixels))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            while !video.isReadyForMoreMediaData { usleep(1000) }
            adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps)))
        }
        video.markAsFinished()
        let samples = 48000 * frames / fps
        for (index, input) in audioInputs.enumerated() {
            let buffer = try markedSamples(channels: audioTracks[index], samples: samples)
            while !input.isReadyForMoreMediaData { usleep(1000) }
            XCTAssertTrue(input.append(buffer))
            input.markAsFinished()
        }
        let done = expectation(description: "write")
        writer.finishWriting { done.fulfill() }
        wait(for: [done], timeout: 30)
        XCTAssertEqual(writer.status, .completed, "\(writer.error?.localizedDescription ?? "")")
        return url
    }

    /// Constant 16-bit samples, channel N holding N × 0x1000, so a channel
    /// can be told apart after it has been read out.
    private func markedSamples(channels: Int, samples: Int) throws -> CMSampleBuffer {
        var format = AudioStreamBasicDescription(
            mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: UInt32(2 * channels), mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(2 * channels), mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 16, mReserved: 0)
        var description: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &format, layoutSize: 0, layout: nil,
                                       magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                       formatDescriptionOut: &description)
        let length = samples * channels * 2
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: length,
                                           blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                           dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag,
                                           blockBufferOut: &block)
        let data = try XCTUnwrap(block)
        var bytes = [UInt8](repeating: 0, count: length)
        for i in stride(from: 0, to: length, by: 2) {
            bytes[i + 1] = UInt8(((i / 2) % channels + 1) * 0x10)      // high byte of N × 0x1000
        }
        CMBlockBufferReplaceDataBytes(with: bytes, blockBuffer: data, offsetIntoDestination: 0, dataLength: length)
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: data, formatDescription: try XCTUnwrap(description),
            sampleCount: samples, presentationTimeStamp: .zero, packetDescriptions: nil,
            sampleBufferOut: &sample)
        return try XCTUnwrap(sample)
    }

    private func video(_ url: URL, fps: Double = 25, seconds: Double) -> DCPPictureSource {
        DCPPictureSource(name: "Film", path: url.path, sourceWidth: 320, sourceHeight: 180,
                         sourceFrameRate: fps, durationSeconds: seconds,
                         container: .k2, aspect: .flat, colorSpace: .rec709, adaptation: .bradford,
                         rateHandling: .conform, crop: nil)
    }

    /// Two reels (4 and 6 frames) at 25 fps, no essence yet.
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

    func testAVideoGoesOnTheReelItIsPutOnAndSaysItsShape() throws {
        let (store, cpl) = makeStore()
        let id = store.addPictureSource(video(dir.appendingPathComponent("x.mov"), seconds: 0.4))
        XCTAssertTrue(store.placePictureSource(id, onReel: 1, of: cpl))
        let ref = try XCTUnwrap(store.project.compositions[0].reels[1].picture)
        XCTAssertEqual(ref.sourceTrackID, id)
        XCTAssertNil(ref.filePath, "linked, not encoded")
        XCTAssertEqual(ref.intrinsicDuration, 10)
        XCTAssertEqual(ref.duration, 6)
        XCTAssertEqual(ref.aspectRaw, "1998 1080", "ScreenAspectRatio is required in the CPL")
        XCTAssertEqual(ref.frameRateRaw, "25 1")
        XCTAssertNotEqual(store.project.compositions[0].reels[0].pictureSourceID, id, "reel 1 is left alone")
    }

    /// Reel 2 is 6 frames at 25 fps of a 2K picture with no rate chosen —
    /// 110 Mb/s: 3.3 MB. The frames are deleted as they are wrapped, so that
    /// is the whole of it on a cloning drive; a rewrap, or a drive that
    /// copies, needs it twice.
    func testTheSpaceEstimateCountsOnePictureCopyUnlessThePackageNeedsAnother() {
        let (store, cpl) = makeStore()
        let id = store.addPictureSource(video(dir.appendingPathComponent("x.mov"), seconds: 0.4))
        XCTAssertTrue(store.placePictureSource(id, onReel: 1, of: cpl))
        let composition = store.project.compositions[0]
        let picture = 6.0 / 25 * 110_000_000 / 8
        func estimate(rewrap: Bool, clones: Bool) -> Double {
            Double(DCPSourceMaterializer.estimatedBytes(for: composition, in: store.project,
                                                       rewrap: rewrap, destinationClones: clones))
        }
        XCTAssertEqual(estimate(rewrap: false, clones: true), picture * 1.03, accuracy: 1)
        XCTAssertEqual(estimate(rewrap: true, clones: true), picture * 2 * 1.03, accuracy: 1)
        XCTAssertEqual(estimate(rewrap: false, clones: false), picture * 2 * 1.03, accuracy: 1)
    }

    /// What the office Macs read on 2026-12-04: the NAS share answers 0 for
    /// "important usage" while 108 TB are free, which refused every video
    /// export to the NAS. Zero falls back to the plain figure; a local disk
    /// keeps the important-usage one (it counts purgeable space); nothing
    /// known means no check rather than a refusal.
    func testANetworkShareIsNotZeroBytesFree() {
        let nasFree = 108_520_000_000_000
        XCTAssertEqual(DCPSourceMaterializer.availableBytes(importantUsage: 0, plain: nasFree), Int64(nasFree))
        XCTAssertEqual(DCPSourceMaterializer.availableBytes(importantUsage: 70_960_000_000, plain: 52_870_000_000),
                       70_960_000_000, "local APFS: purgeable space counts")
        XCTAssertEqual(DCPSourceMaterializer.availableBytes(importantUsage: 0, plain: 0), 0, "a full disk is still full")
        XCTAssertNil(DCPSourceMaterializer.availableBytes(importantUsage: 0, plain: nil))
        XCTAssertNil(DCPSourceMaterializer.availableBytes(importantUsage: nil, plain: nil))
    }

    /// The real call on a real directory gives a positive figure.
    func testTheFreeSpaceOfATemporaryFolderIsKnown() throws {
        let bytes = try XCTUnwrap(DCPSourceMaterializer.availableBytes(at: dir))
        XCTAssertGreaterThan(bytes, 0)
    }

    func testConformAndResampleCountFramesDifferently() {
        var source = video(dir.appendingPathComponent("x.mov"), fps: 23.976, seconds: 100)
        XCTAssertEqual(source.frameCount(atRate: 24), 2398, "every source frame is kept")
        source.rateHandling = .resample
        XCTAssertEqual(source.frameCount(atRate: 24), 2400, "the running time is held")
        XCTAssertNil(source.profile(rate: 23), "23 fps is not a DCI rate")
    }

    func testNewSettingsReDescribeEveryReelItIsOn() throws {
        let (store, cpl) = makeStore()
        var source = video(dir.appendingPathComponent("x.mov"), seconds: 0.4)
        store.addPictureSource(source)
        store.placePictureSource(source.id, onReel: 1, of: cpl)
        let before = try XCTUnwrap(store.project.compositions[0].reels[1].picture)
        source.aspect = .scope
        store.updatePictureSource(source)
        let after = try XCTUnwrap(store.project.compositions[0].reels[1].picture)
        XCTAssertEqual(after.uuid, before.uuid)
        XCTAssertEqual(after.duration, before.duration)
        XCTAssertEqual(after.aspectRaw, "2048 858")
    }

    func testRemovingAVideoEmptiesItsSlots() {
        let (store, cpl) = makeStore()
        let id = store.addPictureSource(video(dir.appendingPathComponent("x.mov"), seconds: 0.4))
        store.placePictureSource(id, onReel: 0, of: cpl)
        store.removePictureSource(id)
        XCTAssertNil(store.project.pictureSources)
        XCTAssertNil(store.project.compositions[0].reels[0].picture)
    }

    // MARK: Sound inside a video

    func testChannelsAreCountedAcrossTheAudioTracksInOrder() {
        XCTAssertEqual(DCPVideoAudio.locate(channel: 1, in: [1, 1, 1, 1, 1, 1])?.track, 0)
        XCTAssertEqual(DCPVideoAudio.locate(channel: 6, in: [1, 1, 1, 1, 1, 1])?.track, 5)
        XCTAssertEqual(DCPVideoAudio.locate(channel: 3, in: [2, 2]).map { [$0.track, $0.channel] }, [1, 1])
        XCTAssertNil(DCPVideoAudio.locate(channel: 5, in: [2, 2]))
    }

    func testAVideosAudioTracksAreFoundAndReadOut() throws {
        let movie = try makeMovie(frames: 10, fps: 25, audioTracks: [1, 1])
        let layout = try XCTUnwrap(DCPVideoAudio.layout(of: movie))
        XCTAssertEqual(layout.channelsPerTrack, [1, 1])
        let wavs = try DCPVideoAudio.extractTrack(1, of: movie, into: dir, prefix: "track2")
        XCTAssertEqual(wavs.map(\.lastPathComponent), ["track2-ch1.wav"])
        let probe = try XCTUnwrap(DCPWAVProbe.probe(wavs[0]))
        XCTAssertEqual(probe.channelCount, 1)
        XCTAssertEqual(probe.sampleRateHz, 48000)
        XCTAssertEqual(probe.bitsPerSample, 24)
        XCTAssertEqual(probe.durationSeconds, 0.4, accuracy: 0.02)
        XCTAssertNil(DCPVideoAudio.layout(of: try makeMovie(frames: 2, fps: 25, audioTracks: [])))
    }

    /// A multichannel track comes out as one mono WAV per channel, each with
    /// its own channel's samples — a feature's 5.1 track does not fit in one
    /// WAV, and the sound writer takes mono files like any stem.
    func testAMultichannelTrackIsReadOutAsOneMonoWAVPerChannel() throws {
        let movie = try makeMovie(frames: 10, fps: 25, audioTracks: [6])
        let wavs = try DCPVideoAudio.extractTrack(0, of: movie, into: dir, prefix: "mix")
        XCTAssertEqual(wavs.map(\.lastPathComponent), (1...6).map { "mix-ch\($0).wav" })
        for (index, wav) in wavs.enumerated() {
            let probe = try XCTUnwrap(DCPWAVProbe.probe(wav))
            XCTAssertEqual(probe.channelCount, 1)
            XCTAssertEqual(probe.bitsPerSample, 24)
            XCTAssertEqual(probe.durationSeconds, 0.4, accuracy: 0.02)
            // 24-bit little-endian: channel N's 0xN000 is 0x00 0x00 0xN0.
            let data = try Data(contentsOf: wav)
            XCTAssertEqual(Array(data[44..<47]), [0, 0, UInt8((index + 1) * 0x10)], "channel \(index + 1)")
            XCTAssertEqual(Array(data[(data.count - 3)...]), [0, 0, UInt8((index + 1) * 0x10)], "channel \(index + 1), last sample")
        }
    }

    /// A 5.1 track routed from a video reaches the sound track file with
    /// each channel in its own slot — the mono files are addressed per channel.
    func testAVideos51TrackIsWrittenPerChannelAtExport() throws {
        let movie = try makeMovie(frames: 10, fps: 25, audioTracks: [6])
        var routing = DCPAudioRouting(soundfieldGroup: .fiveOne, useMCA: false)
        for channel in 1...6 {
            var assignment = DCPChannelAssignment(sourcePath: movie.path, channelInFile: channel)
            assignment.sourceChannelCount = 6
            assignment.sourceSampleRateHz = 48000
            assignment.sourceDurationSeconds = 0.4
            routing.assignments[channel] = assignment
        }
        let (store, cpl) = makeStore()
        let id = store.addSoundSource(try XCTUnwrap(DCPSoundSource(routing: routing)))
        store.placeSoundSource(id, onReel: 0, of: cpl)

        let written = try DCPSourceMaterializer.materialize(
            store.project.compositions[0], project: store.project, scratch: dir.appendingPathComponent("s"))
        let ref = try XCTUnwrap(written.reels[0].sound)
        let pcm = try XCTUnwrap(SMPTEMXFWriter.probePCM(URL(fileURLWithPath: try XCTUnwrap(ref.filePath))))
        XCTAssertEqual(pcm.channelCount, 6)
        XCTAssertEqual(pcm.durationSeconds, 4.0 / 25, accuracy: 0.001)
    }

    /// The video's two mono tracks as L and R of a stereo sound source,
    /// written per reel at export like any other sound.
    func testAVideosSoundIsWrittenPerReelAtExport() throws {
        let movie = try makeMovie(frames: 10, fps: 25, audioTracks: [1, 1])
        var routing = DCPAudioRouting(soundfieldGroup: .stereo, useMCA: false)
        for (key, channel) in [(1, 1), (2, 2)] {
            var assignment = DCPChannelAssignment(sourcePath: movie.path, channelInFile: channel)
            assignment.sourceChannelCount = 2
            assignment.sourceSampleRateHz = 48000
            assignment.sourceDurationSeconds = 0.4
            routing.assignments[key] = assignment
        }
        let (store, cpl) = makeStore()
        let id = store.addSoundSource(try XCTUnwrap(DCPSoundSource(routing: routing)))
        store.placeSoundSource(id, onReel: 1, of: cpl)

        let written = try DCPSourceMaterializer.materialize(
            store.project.compositions[0], project: store.project, scratch: dir.appendingPathComponent("s"))

        let ref = try XCTUnwrap(written.reels[1].sound)
        let pcm = try XCTUnwrap(SMPTEMXFWriter.probePCM(URL(fileURLWithPath: try XCTUnwrap(ref.filePath))))
        XCTAssertEqual(pcm.channelCount, 2)
        XCTAssertEqual(pcm.durationSeconds, 6.0 / 25, accuracy: 0.001)
        XCTAssertNil(written.reels[0].sound, "reel 1 is left alone")
    }

    // MARK: Picture at export

    /// Reel 2 is frames 3–8 of the video: only those six are encoded, into a
    /// track file carrying the slot's own AssetUUID and geometry.
    func testAVideoIsEncodedPerReelAtExport() throws {
        try XCTSkipUnless(J2KEncoder().isAvailable, "grk_compress not available")
        let movie = try makeMovie(frames: 10, fps: 25, audioTracks: [])
        let (store, cpl) = makeStore()
        let id = store.addPictureSource(video(movie, seconds: 0.4))
        store.placePictureSource(id, onReel: 1, of: cpl)
        var composition = store.project.compositions[0]
        composition.reels[1].picture?.entryPoint = 3
        XCTAssertTrue(DCPSourceMaterializer.warnings(for: composition, in: store.project).isEmpty,
                      "\(DCPSourceMaterializer.warnings(for: composition, in: store.project))")

        let written = try DCPSourceMaterializer.materialize(
            composition, project: store.project, scratch: dir.appendingPathComponent("s"))

        let ref = try XCTUnwrap(written.reels[1].picture)
        XCTAssertEqual(ref.uuid, composition.reels[1].picture?.uuid)
        XCTAssertEqual(ref.duration, 6)
        XCTAssertEqual(ref.intrinsicDuration, 6)
        XCTAssertEqual(ref.entryPoint, 0)
        XCTAssertEqual(ref.aspectRaw, "1998 1080")
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(ref.filePath)))
    }

    func testASpanPastTheEndOfTheVideoIsSaid() throws {
        let (store, cpl) = makeStore()
        let id = store.addPictureSource(video(dir.appendingPathComponent("x.mov"), seconds: 0.4))
        store.placePictureSource(id, onReel: 1, of: cpl)
        var composition = store.project.compositions[0]
        composition.reels[1].picture?.entryPoint = 6          // 6 + 6 > 10
        let warnings = DCPSourceMaterializer.warnings(for: composition, in: store.project)
        XCTAssertTrue(warnings.contains { $0.contains("never padded") }, "\(warnings)")
    }
}
