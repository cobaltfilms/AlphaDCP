import Foundation
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubWaveform
import AlphaDCPKit

// MARK: - Waveforms for the timeline's sound lane (1.1.0)
//
// Runs the discrete-channel analysis for the open composition and publishes
// the result. Deliberately NOT on AlphaDCPModel: the analysis is slow, it
// reports progress, and putting that on the model would redraw the whole
// window for every percentage point.
//
// Nothing here writes a WAV. `streamDiscreteAudio` pipes the PCM in and the
// accumulator buckets it as it arrives — a two-hour 16-channel feature would
// be an eleven-gigabyte file if it were kept.
@MainActor
final class TimelineWaveformStore: ObservableObject {

    @Published private(set) var peaks: MultiChannelPeaks?
    @Published private(set) var isAnalysing = false
    @Published private(set) var progress: Double = 0
    /// Set when analysis failed. Never surfaced as an alert: a timeline with no
    /// waveform is a degraded timeline, not a broken package, and a modal for
    /// it would interrupt work the operator can perfectly well continue.
    @Published private(set) var failure: String?
    /// The channels the analysis found, known as soon as the audio's format
    /// is — long before the peaks are — so the lane can lay out its channel
    /// rows while the analysis runs.
    @Published private(set) var channelCount: Int?

    /// Identity of what `peaks` describes, so re-selecting the same
    /// composition does not re-analyse a feature.
    private var loadedKey: String?
    private var task: Task<Void, Never>?

    // MARK: Loading

    /// `project` resolves linked sound sources, which are drawn from their
    /// playback preview (DCPSourcePreview) — without it their reels are silent.
    func load(composition: DCPComposition?, contentKeys: [UUID: Data], project: DCPProject? = nil) {
        guard let composition else { clear(); return }
        let key = Self.identity(of: composition)
        guard key != loadedKey else { return }

        task?.cancel()
        loadedKey = key
        peaks = nil
        failure = nil
        progress = 0
        channelCount = nil
        isAnalysing = true

        task = Task { [weak self] in
            let result = await Self.analyse(composition: composition, project: project,
                                            contentKeys: contentKeys, channels: { count in
                Task { @MainActor [weak self] in
                    guard let self, self.loadedKey == key else { return }
                    self.channelCount = count
                }
            }) { fraction in
                Task { @MainActor [weak self] in self?.progress = fraction }
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.loadedKey == key else { return }
                self.isAnalysing = false
                switch result {
                case .success(let p): self.peaks = p
                case .failure(let e): self.failure = e.localizedDescription
                }
            }
        }
    }

    func clear() {
        task?.cancel()
        task = nil
        loadedKey = nil
        peaks = nil
        failure = nil
        progress = 0
        channelCount = nil
        isAnalysing = false
    }

    /// What the current analysis describes. Includes each reel's sound asset
    /// AND its reel duration: swapping a sound file changes the waveform, and
    /// so does re-timing the reel it sits in, because the plan windows the
    /// audio to the reel rather than to the file.
    static func identity(of composition: DCPComposition) -> String {
        var parts: [String] = [composition.uuid.uuidString]
        for reel in composition.reels {
            parts.append(reel.sound?.uuid.uuidString ?? "-")
            parts.append(String(reel.sound?.entryPoint ?? 0))
            parts.append(String(reel.durationEditUnits))
        }
        return parts.joined(separator: "|")
    }

    // MARK: Analysis

    private static func analyse(
        composition: DCPComposition,
        project: DCPProject?,
        contentKeys: [UUID: Data],
        channels: @escaping @Sendable (Int) -> Void,
        progress: @escaping @Sendable (Double) -> Void
    ) async -> Result<MultiChannelPeaks, Error> {
        await Task.detached(priority: .utility) { () -> Result<MultiChannelPeaks, Error> in
            let extractor = DCPMediaExtractor()
            let readable: DCPComposition
            do {
                readable = try project.map { try DCPSourcePreview.playable(composition, project: $0) }
                    ?? composition
            } catch {
                return .failure(error)
            }
            extractor.contentKeys = contentKeys

            var accumulator: MultiChannelPeakAccumulator?
            var expectedFrames = 1
            var lastReported = -1

            do {
                try extractor.streamDiscreteAudio(
                    composition: readable,
                    onFormat: { channelCount, rate, duration in
                        channels(channelCount)
                        accumulator = MultiChannelPeakAccumulator(duration: duration, sampleRate: rate)
                        expectedFrames = max(1, Int(duration * rate))
                    },
                    chunk: { samples, frames, channels in
                        accumulator?.append(int16: samples, frames: frames, channels: channels)
                        // Reported in whole percent. ffmpeg delivers thousands
                        // of chunks; hopping to the main actor for each one
                        // would cost more than the analysis.
                        if let seen = accumulator?.framesSeen {
                            let percent = seen * 100 / expectedFrames
                            if percent != lastReported {
                                lastReported = percent
                                progress(Double(percent) / 100)
                            }
                        }
                    })
            } catch {
                return .failure(error)
            }

            guard let accumulator, !accumulator.isEmpty else {
                return .failure(TimelineWaveformError.noAudio)
            }
            return .success(accumulator.finish())
        }.value
    }
}

enum TimelineWaveformError: LocalizedError {
    case noAudio

    var errorDescription: String? {
        switch self {
        case .noAudio:
            return String(localized: "This composition has no sound to draw a waveform from.")
        }
    }
}
