import Foundation
import AVFoundation
import AlphaSubDCPNaming

// MARK: - The sound inside a video file
//
// A video brought in as picture often carries its mix: one multichannel track,
// or — a ProRes master's habit — one mono track per channel. Import Video
// offers it as a sound source in the same step, so the file is imported once.
//
// A routing names a video's channel by its position across ALL its audio
// tracks in order: six mono tracks are channels 1 to 6, one 5.1 track is
// channels 1 to 6 too. The routing keeps naming the file the operator chose;
// the tracks are read into WAVs only when the DCP is exported (or previewed),
// by `DCPSourceMaterializer`, and from there it is the ordinary sound writer.

public enum DCPVideoAudio {

    public struct Layout: Equatable, Sendable {
        /// Channels in each audio track, in track order.
        public var channelsPerTrack: [Int]
        public var sampleRate: Double
        public var durationSeconds: Double
        public var totalChannels: Int { channelsPerTrack.reduce(0, +) }

        public init(channelsPerTrack: [Int], sampleRate: Double = 48000, durationSeconds: Double = 0) {
            self.channelsPerTrack = channelsPerTrack
            self.sampleRate = sampleRate
            self.durationSeconds = durationSeconds
        }

        /// The layout Import Video proposes, read from the shape of the
        /// tracks and not only from how many channels they add up to.
        ///
        /// A master with a 5.1 track and a stereo track (a 5.1 mix and its
        /// downmix — "6, 2") is eight channels, and eight read as 7.1 DS: the
        /// downmix landed in the rear surrounds. Tracks that are all mono, or
        /// all stereo pairs, are one mix split up, so they still add up.
        ///
        /// Otherwise one track is the mix and the others are extras: the
        /// first track that is a cinema mix — 5.1, 6.1 or 7.1 — wherever it
        /// is, and the first track when there is none (a track of ten or
        /// sixteen channels is no layout this can name, and does not decide).
        /// Until 2026-12-30 it was always the first, and a master whose
        /// stereo track comes before its 5.1 ("2, 6": two real clips in
        /// seven) was proposed as stereo, the 5.1 left out without a word.
        public var suggestedSoundfieldGroup: DCPSoundfieldGroup? {
            guard !channelsPerTrack.isEmpty else { return nil }
            if tracksAreOneMix {
                return DCPAudioRouting.soundfieldGroup(forInterleavedChannelCount: totalChannels)
            }
            let mix = channelsPerTrack.first {
                $0 >= 6 && DCPAudioRouting.soundfieldGroup(forInterleavedChannelCount: $0) != nil
            } ?? channelsPerTrack[0]
            return DCPAudioRouting.soundfieldGroup(forInterleavedChannelCount: mix)
        }

        /// One track, or tracks that are all mono or all stereo pairs: one
        /// mix, however it was split.
        private var tracksAreOneMix: Bool {
            channelsPerTrack.count == 1
                || channelsPerTrack.allSatisfy { $0 == 1 }
                || channelsPerTrack.allSatisfy { $0 == 2 }
        }

        /// The video's channels a layout is read from, counted across its
        /// tracks: where they start (0 is the first channel of the first
        /// track) and how many there are.
        ///
        /// One mix split over the tracks is read from the start. Otherwise
        /// the layout is read from the first track that is that layout — 5.1
        /// from the six-channel track of "2, 6", and stereo from the pair of
        /// "6, 2" rather than from the 5.1's left and right — and from the
        /// start when no track is.
        public func channelSpan(for group: DCPSoundfieldGroup) -> (first: Int, count: Int) {
            guard !tracksAreOneMix else { return (0, totalChannels) }
            var first = 0
            for count in channelsPerTrack {
                if DCPAudioRouting.soundfieldGroup(forInterleavedChannelCount: count) == group {
                    return (first, count)
                }
                first += count
            }
            return (0, totalChannels)
        }

        /// The video's channel each channel of `group` is read from, keyed
        /// as the routing keys its slots (`DCPAudioRouting.Slot.key`): the
        /// n-th channel of the layout takes the n-th channel of its span, as
        /// far as both go. Channels are counted across the tracks, from 1.
        ///
        /// Counted over the layout's own channels, not over the slots of the
        /// track file: Bv2.1 lists all sixteen, with mono's centre third and
        /// the rear pair of 7.1 eleventh and twelfth, and counting those
        /// positions left a mono video without sound and a 7.1 one without
        /// its rear surrounds.
        public func proposedChannelMap(for group: DCPSoundfieldGroup, profile: DCPProfile) -> [Int: Int] {
            let span = channelSpan(for: group)
            var map: [Int: Int] = [:]
            var position = 0
            for slot in DCPAudioRouting(soundfieldGroup: group).slots(for: profile) {
                guard case .mainGroup = slot.role else { continue }
                if position < span.count { map[slot.key] = span.first + position + 1 }
                position += 1
            }
            return map
        }
    }

    public enum ExtractError: LocalizedError {
        case noTrack(String, Int)
        case readFailed(String, String)
        case tooLong(String)

        public var errorDescription: String? {
            switch self {
            case .noTrack(let name, let track):
                let t = "\(track)"
                return String(localized: "“\(name)” has no audio track \(t).")
            case .readFailed(let name, let reason):
                return String(localized: "Couldn't read the sound of “\(name)”: \(reason)")
            case .tooLong(let name):
                return String(localized: "An audio track of “\(name)” is too long for a WAV — split the video's sound into shorter or fewer-channel tracks.")
            }
        }
    }

    /// Files this reads sound out of rather than taking as WAVs.
    public static func isVideoContainer(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        return ["mov", "mp4", "m4v"].contains(url.pathExtension.lowercased()) || MXFMaster.isMaster(url)
    }

    /// The video's audio tracks, or nil when it has none.
    public static func layout(of url: URL) -> Layout? {
        let asset = AVURLAsset(url: url)
        let tracks = asset.tracks(withMediaType: .audio)
        guard !tracks.isEmpty else { return nil }
        var channels: [Int] = []
        var rate = 48000.0
        for track in tracks {
            let description = track.formatDescriptions.first.map { $0 as! CMAudioFormatDescription }
            let stream = description.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
            channels.append(max(1, Int(stream?.mChannelsPerFrame ?? 1)))
            if let sampleRate = stream?.mSampleRate, sampleRate > 0 { rate = sampleRate }
        }
        return Layout(channelsPerTrack: channels, sampleRate: rate,
                      durationSeconds: CMTimeGetSeconds(asset.duration))
    }

    /// The track, and the channel within it, that a channel counted across all
    /// tracks is (both 1-based channel numbers; the track is a 0-based index).
    public static func locate(channel: Int, in channelsPerTrack: [Int]) -> (track: Int, channel: Int)? {
        guard channel > 0 else { return nil }
        var remaining = channel
        for (index, count) in channelsPerTrack.enumerated() {
            if remaining <= count { return (index, remaining) }
            remaining -= count
        }
        return nil
    }

    /// The most 24-bit samples one WAV holds: its sizes are 32-bit fields.
    static let maxWAVSampleBytes = Int(UInt32.max) - 36

    /// Audio track `index` of a video, as one 48 kHz / 24-bit PCM WAV per
    /// channel, in channel order, named `<prefix>-ch<N>.wav` in `directory`.
    ///
    /// One channel per file, not the track as it is: a WAV's size fields are
    /// 32-bit, so a feature's 5.1 track at 48 kHz / 24-bit (5 GB for 100
    /// minutes) does not fit in one. A mono file holds six hours.
    public static func extractTrack(_ index: Int, of url: URL,
                                    into directory: URL, prefix: String,
                                    progress: ((Double) -> Void)? = nil) throws -> [URL] {
        let name = url.lastPathComponent
        let asset = AVURLAsset(url: url)
        let tracks = asset.tracks(withMediaType: .audio)
        guard tracks.indices.contains(index) else { throw ExtractError.noTrack(name, index + 1) }
        // Refuse before reading, not after writing four gigabytes.
        let seconds = CMTimeGetSeconds(tracks[index].timeRange.duration)
        let expectedBytes = seconds.isFinite ? Int(seconds * 48000) * 3 : 0
        var lastReported = 0.0
        if seconds.isFinite, Int(seconds * 48000) * 3 > maxWAVSampleBytes {
            throw ExtractError.tooLong(name)
        }
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) }
        catch { throw ExtractError.readFailed(name, error.localizedDescription) }
        // 32-bit integer out of the decoder at 48 kHz — resampled here if the
        // video is not — and cut to 24 bits on the way to disk. The channel
        // count is left as the track's own.
        let output32 = AVAssetReaderTrackOutput(track: tracks[index], outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48000,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output32.alwaysCopiesSampleData = false
        guard reader.canAdd(output32) else {
            throw ExtractError.readFailed(name, String(localized: "the track can't be read as PCM"))
        }
        reader.add(output32)
        guard reader.startReading() else {
            throw ExtractError.readFailed(name, reader.error?.localizedDescription ?? "")
        }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var outputs: [URL] = []
        var handles: [FileHandle] = []
        defer { for handle in handles { try? handle.close() } }
        var channels = 0
        var dataBytes = 0                           // per file; every file is the same length
        while let sample = output32.copyNextSampleBuffer() {
            if channels == 0, let format = CMSampleBufferGetFormatDescription(sample),
               let stream = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
                channels = max(1, Int(stream.mChannelsPerFrame))
                for channel in 1...channels {
                    let output = directory.appendingPathComponent("\(prefix)-ch\(channel).wav")
                    FileManager.default.createFile(atPath: output.path, contents: nil)
                    let handle = try FileHandle(forWritingTo: output)
                    handle.write(Data(count: 44))   // header, written for real at the end
                    outputs.append(output)
                    handles.append(handle)
                }
            }
            guard channels > 0, let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            guard length > 0 else { continue }
            var wide = [UInt8](repeating: 0, count: length)
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: &wide)
            // Little-endian 32-bit interleaved samples: the top three bytes of
            // each are the 24-bit sample, bit for bit, dealt to its channel.
            let frames = length / (4 * channels)
            var packed = [[UInt8]](repeating: [UInt8](repeating: 0, count: frames * 3), count: channels)
            var i = 0
            for frame in 0..<frames {
                let o = frame * 3
                for channel in 0..<channels {
                    packed[channel][o] = wide[i + 1]
                    packed[channel][o + 1] = wide[i + 2]
                    packed[channel][o + 2] = wide[i + 3]
                    i += 4
                }
            }
            for (channel, handle) in handles.enumerated() { handle.write(Data(packed[channel])) }
            dataBytes += frames * 3
            if dataBytes > maxWAVSampleBytes { throw ExtractError.tooLong(name) }
            if let progress, expectedBytes > 0 {
                let within = min(1, Double(dataBytes) / Double(expectedBytes))
                if within - lastReported >= 0.01 { lastReported = within; progress(within) }
            }
        }
        if reader.status == .failed {
            throw ExtractError.readFailed(name, reader.error?.localizedDescription ?? "")
        }
        if handles.isEmpty {
            // A track with no samples still answers for its channels.
            let description = tracks[index].formatDescriptions.first.map { $0 as! CMAudioFormatDescription }
            let stream = description.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
            channels = max(1, Int(stream?.mChannelsPerFrame ?? 1))
            for channel in 1...channels {
                let output = directory.appendingPathComponent("\(prefix)-ch\(channel).wav")
                FileManager.default.createFile(atPath: output.path, contents: nil)
                handles.append(try FileHandle(forWritingTo: output))
                outputs.append(output)
            }
        }
        for handle in handles {
            try handle.seek(toOffset: 0)
            handle.write(wavHeader(channels: 1, dataBytes: dataBytes))
        }
        return outputs
    }

    static func wavHeader(channels: Int, dataBytes: Int) -> Data {
        var bytes = [UInt8]()
        func append(_ text: String) { bytes.append(contentsOf: text.utf8) }
        func u32(_ value: Int) { bytes.append(contentsOf: (0..<4).map { UInt8((value >> (8 * $0)) & 0xFF) }) }
        func u16(_ value: Int) { bytes.append(contentsOf: (0..<2).map { UInt8((value >> (8 * $0)) & 0xFF) }) }
        append("RIFF"); u32(36 + dataBytes); append("WAVE")
        append("fmt "); u32(16); u16(1); u16(channels); u32(48000)
        u32(48000 * channels * 3); u16(channels * 3); u16(24)
        append("data"); u32(dataBytes)
        return Data(bytes)
    }
}
