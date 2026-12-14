import Foundation

// MARK: - WAV header probe
//
// Reads the RIFF/fmt/data headers directly — no AVFoundation, no ffprobe —
// so the importer and the audio routing sheet can show bit depth, sample
// rate, channel count and duration for PCM WAV sources. Returns nil for
// non-WAV or unparsable files; the UI then simply shows "—" and the importer
// fails the file with a readable reason.
//
// This is display and validation data only — what the Bin and the routing
// sheet show while the operator works. The export is a different question and
// a different parser: `RoutedSourcePrep` asks the bridge, which is the code
// that will actually read the samples, so "will this be accepted?" is never
// answered by an implementation that can drift from the one accepting it.

public struct DCPWAVProbe: Sendable, Equatable {

    /// RIFF fmt chunk's audio format tag: 1 = integer PCM, 3 = IEEE float,
    /// 0xFFFE = extensible (treated as PCM — the sub-format is not chased).
    public var formatTag: Int
    public var channelCount: Int
    public var sampleRateHz: Int
    public var bitsPerSample: Int
    /// Samples per channel — the data chunk size divided by the block align.
    public var totalSamples: Int

    public init(formatTag: Int, channelCount: Int, sampleRateHz: Int,
                bitsPerSample: Int, totalSamples: Int) {
        self.formatTag = formatTag
        self.channelCount = channelCount
        self.sampleRateHz = sampleRateHz
        self.bitsPerSample = bitsPerSample
        self.totalSamples = totalSamples
    }

    public var durationSeconds: Double {
        sampleRateHz > 0 ? Double(totalSamples) / Double(sampleRateHz) : 0
    }

    /// Integer PCM is what a 429-3 sound MXF carries; float would need a
    /// conversion this build does not do. Recorded so the caller can warn
    /// rather than discover it at export.
    public var isIntegerPCM: Bool { formatTag == 1 || formatTag == 0xFFFE }

    public static func probe(_ url: URL) -> DCPWAVProbe? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count >= 44 else { return nil }
        func u16(_ offset: Int) -> Int {
            Int(data[offset]) | Int(data[offset + 1]) << 8
        }
        func u32(_ offset: Int) -> Int {
            Int(data[offset]) | Int(data[offset + 1]) << 8
                | Int(data[offset + 2]) << 16 | Int(data[offset + 3]) << 24
        }
        guard String(decoding: data[0..<4], as: UTF8.self) == "RIFF",
              String(decoding: data[8..<12], as: UTF8.self) == "WAVE" else { return nil }

        var formatTag = 0, channels = 0, rate = 0, bits = 0, blockAlign = 0, dataSize = 0
        var offset = 12
        while offset + 8 <= data.count {
            let chunkID = String(decoding: data[offset..<offset + 4], as: UTF8.self)
            let chunkSize = u32(offset + 4)
            if chunkID == "fmt ", offset + 24 <= data.count {
                formatTag = u16(offset + 8)
                channels = u16(offset + 10)
                rate = u32(offset + 12)
                blockAlign = u16(offset + 20)
                bits = u16(offset + 22)
            } else if chunkID == "data" {
                dataSize = chunkSize
            }
            offset += 8 + chunkSize + (chunkSize & 1) // chunks are word-aligned
        }
        guard channels > 0, rate > 0, bits > 0, blockAlign > 0 else { return nil }
        return DCPWAVProbe(formatTag: formatTag, channelCount: channels,
                           sampleRateHz: rate, bitsPerSample: bits,
                           totalSamples: dataSize / blockAlign)
    }
}
