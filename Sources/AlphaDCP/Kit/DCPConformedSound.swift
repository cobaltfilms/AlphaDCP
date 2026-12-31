import Foundation
import AlphaSubDCPRead

// MARK: - A conformed picture beside sound that kept its speed
//
// Conform keeps every frame of a video and plays them at the composition's
// rate: a 25 fps master in a 24 fps composition runs 4 % slow, a 23.976 one
// 0.1 % fast. Nothing here changes the speed of sound — it is laid down as it
// was recorded — so the sound read out of that same video file has, with
// certainty, the speed the picture had BEFORE the conform. Placed on the same
// reel the two start together and part company: 20 frames in 20 seconds at
// 25 → 24, 3.6 seconds in an hour at 23.976 → 24 — and a later reel of the
// same video starts where the earlier ones left them.
//
// The import sheet says "the sound must be pulled the same way" and offers the
// video's own sound in the same breath, with Conform as the default. The
// export then wrote the package and called it done: at 25 → 24 a validator
// fails it afterwards for a reel whose sound is shorter than its picture, at
// 23.976 → 24 nothing fails at all and the drift is found in a screening room
// (checked on 2026-12-30: reels of 500 picture frames over 480 of sound).
//
// So this pair is refused before anything is written, like a track file at
// the wrong edit rate: no choice made later repairs it. It is asked of the
// video's OWN sound only. A separate mix on the same reel may well have been
// made for the new speed — that is how a conformed master is delivered — and
// its length alone does not say which, so it is left to the operator, who was
// told at import.

public enum DCPConformedSound {

    public struct Finding: Equatable, Sendable {
        /// 0-based.
        public var reelIndex: Int
        /// The furthest apart picture and sound are on the reel.
        public var driftSeconds: Double
        /// The sentence for the operator.
        public var message: String
    }

    /// One finding per reel whose picture is a conformed video and whose
    /// sound is read from that same file, once the two are a frame or more
    /// apart anywhere on the reel. Below a frame nothing is heard and nothing
    /// is said: a 23.976 clip of half a minute, from its start, in a 24 fps
    /// composition is such a reel.
    public static func findings(in composition: DCPComposition, project: DCPProject) -> [Finding] {
        let num = composition.editRateNum, den = composition.editRateDen
        guard num > 0, den > 0 else { return [] }
        let rate = Double(num) / Double(den)
        var found: [Finding] = []
        for (index, reel) in composition.reels.enumerated() {
            guard let pictureRef = reel.picture, let soundRef = reel.sound,
                  let pictureID = reel.pictureSourceID, let soundID = reel.soundSourceID,
                  let picture = project.pictureSources?.first(where: { $0.id == pictureID }),
                  let sound = project.soundSources?.first(where: { $0.id == soundID }),
                  picture.rateHandling == .conform, picture.sourceFrameRate > 0,
                  reads(sound, fileAt: picture.path)
            else { continue }
            // A rate the import sheet takes for the composition's own (it
            // offers no Conform or Resample there) is not a conform at all.
            let source = picture.sourceFrameRate
            guard abs(source - rate) >= 0.001 else { continue }
            // The frames the two play side by side. A reel frame is 1/rate
            // seconds of the sound and 1/source seconds of the video, and
            // both slots count from the start of that video: the picture's
            // entry point in its frames, the sound's in reel frames. So a
            // reel cut an hour in starts as far apart as the hour made them,
            // whatever its own length.
            let frames = Double(min(pictureRef.duration, soundRef.duration))
            guard frames > 0 else { continue }
            let pictureEntry = Double(pictureRef.entryPoint), soundEntry = Double(soundRef.entryPoint)
            let atStart = pictureEntry / source - soundEntry / rate
            let atEnd = (pictureEntry + frames) / source - (soundEntry + frames) / rate
            let drift = max(abs(atStart), abs(atEnd))
            guard drift * rate >= 1 else { continue }

            let reelNumber = "\(index + 1)"
            let from = rateLabel(picture.sourceFrameRate)
            let to = rateLabel(rate)
            let percent = String(format: "%.2f%%", abs(rate / picture.sourceFrameRate - 1) * 100)
            let apart = String(format: "%.2f", drift)
            // One sentence per direction: an interpolated "faster" would stay
            // English in every translation.
            let message = rate > picture.sourceFrameRate
                ? String(localized: "Reel \(reelNumber): “\(picture.name)” is conformed from \(from) to \(to) fps, so its picture plays \(percent) faster, and the sound on this reel is that video's own, which keeps its speed. On this reel they are up to \(apart) s apart. Set the video to Resample, or use a sound made for \(to) fps.")
                : String(localized: "Reel \(reelNumber): “\(picture.name)” is conformed from \(from) to \(to) fps, so its picture plays \(percent) slower, and the sound on this reel is that video's own, which keeps its speed. On this reel they are up to \(apart) s apart. Set the video to Resample, or use a sound made for \(to) fps.")
            found.append(Finding(reelIndex: index, driftSeconds: drift, message: message))
        }
        return found
    }

    /// True when any channel of `sound` is read from the file at `path`.
    private static func reads(_ sound: DCPSoundSource, fileAt path: String) -> Bool {
        let wanted = URL(fileURLWithPath: path).standardizedFileURL.path
        return sound.routing.assignments.values.contains { assignment in
            guard !assignment.isSilence, let source = assignment.sourcePath else { return false }
            return URL(fileURLWithPath: source).standardizedFileURL.path == wanted
        }
    }

    /// "25", or "23.976" for a rate that is not a whole number.
    private static func rateLabel(_ rate: Double) -> String {
        abs(rate - rate.rounded()) < 0.0005 ? "\(Int(rate.rounded()))" : String(format: "%.3f", rate)
    }
}
