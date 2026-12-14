import Foundation
import AlphaSubDCPRead

// MARK: - A composition cut down to the frames being scanned
//
// Credits detection listens to the sound of the head and tail windows only.
// `DCPMediaExtractor.streamDiscreteAudio` reads whole compositions — for a
// feature that is two hours of discrete PCM through ffmpeg to answer a
// question about the last fifteen minutes. Handing it a composition that IS
// the last fifteen minutes needs nothing new from the extractor: the reel
// plan it already follows windows each reel by its assets' EntryPoint and
// Duration, so trimming those is the whole job.

extension DCPComposition {

    /// The composition restricted to composition frames `range`.
    ///
    /// Reels outside the range are dropped. A reel the range cuts into keeps
    /// only its part: each asset's entry point moves in by the frames cut from
    /// the front, and its duration shrinks to what remains. Frame 0 of the
    /// result is frame `range.lowerBound` of the original, so sound read from
    /// it lines up with the picture samples by adding that offset back.
    /// Markers are left behind — nothing reading the window needs them.
    public func windowed(_ range: Range<Int>) -> DCPComposition {
        var result = self
        result.reels = []
        var start = 0
        for reel in reels {
            let duration = reel.durationEditUnits
            defer { start += duration }
            let lo = max(range.lowerBound, start), hi = min(range.upperBound, start + duration)
            guard hi > lo else { continue }
            let cut = lo - start
            let keep = hi - lo

            var trimmed = reel
            trimmed.markers = nil
            func trim(_ ref: DCPAssetRef?) -> DCPAssetRef? {
                guard var ref else { return nil }
                ref.entryPoint += cut
                ref.duration = max(0, min(ref.duration - cut, keep))
                return ref
            }
            trimmed.picture = trim(reel.picture)
            trimmed.sound = trim(reel.sound)
            trimmed.subtitle = trim(reel.subtitle)
            result.reels.append(trimmed)
        }
        return result
    }
}
