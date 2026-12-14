import Foundation
import AlphaSubCore
import AlphaSubDCPRead

// MARK: - Subtitles timed against another hour
//
// A subtitle file is very often timed against a programme that starts at
// 01:00:00:00 (broadcast and most NLE timelines) or 10:00:00:00 (European
// broadcast masters). A DCP composition starts at 00:00:00:00. Dropped into a
// project as it is, such a file puts its first cue an hour after the film
// began — on a ninety-minute film, most of the subtitles land after the last
// frame, and the ones that do show are an hour late.
//
// Nothing about it is ambiguous once the film's length is known, and the
// correction is arithmetic: take the whole hours off every time-in and
// time-out. It is done here, on the cues the project already holds, rather
// than by sending the track to AlphaSUB and back for one subtraction.

public enum SubtitleHourOffset {

    /// What was found: how many whole hours the cues sit past the start, and
    /// the first cue's time as the file states it.
    public struct Finding: Equatable, Sendable {
        public let hours: Int
        public let firstCue: Timecode
        public let lastCueEnd: Timecode
        /// The film's length in seconds, when a composition gave one.
        public let filmDurationSeconds: Double?

        /// "01:00:00:00" — the base the file was timed against.
        public var baseLabel: String {
            String(format: "%02d:00:00:00", hours)
        }
    }

    /// The hour offset of `track`'s cues, or nil when they sit where the film
    /// is.
    ///
    /// With a film length to compare against, a track is out of range only
    /// when its first cue is an hour or more in AND its last cue runs past the
    /// end — a two-hour film whose first line is spoken at 01:02:00 is in
    /// range and is left alone. Without one (no picture on the reels yet), an
    /// hour or more before the first cue is all there is to go on.
    public static func detect(in track: Track, filmDurationSeconds: Double?) -> Finding? {
        guard let first = track.subtitles.map(\.startTime).min(),
              let last = track.subtitles.map(\.endTime).max() else { return nil }
        // A DCP subtitle document that declares its own StartTime is already
        // taken back to zero by the export (and by the overlay) using the
        // track's `timecodeOffset`. Its cues are judged where they will land,
        // or a 01:00:00:00 document would be "rebased" here and then shifted
        // a second time on the way out — to negative times.
        let declared = track.timecodeOffset?.seconds ?? 0
        let firstSeconds = first.seconds - declared
        let lastSeconds = last.seconds - declared
        let hours = Int(firstSeconds / 3600)
        guard hours >= 1 else { return nil }
        let duration = filmDurationSeconds.flatMap { $0 > 0 ? $0 : nil }
        if let duration, lastSeconds <= duration + 0.5 { return nil }
        return Finding(hours: hours, firstCue: first, lastCueEnd: last,
                       filmDurationSeconds: duration)
    }

    /// `track` with `hours` whole hours taken off every cue.
    ///
    /// Counted in each timecode's own frame rate, so a drop-frame time loses
    /// an hour of ITS frames and every cue keeps its minutes, seconds and
    /// frames exactly. A cue that would start before zero is held at zero
    /// rather than written as a negative time.
    public static func rebased(_ track: Track, removingHours hours: Int) -> Track {
        guard hours > 0 else { return track }
        var copy = track
        copy.subtitles = track.subtitles.map { cue in
            var moved = cue
            moved.startTime = shifted(cue.startTime, hours: hours)
            moved.endTime = shifted(cue.endTime, hours: hours)
            return moved
        }
        return copy
    }

    private static func shifted(_ time: Timecode, hours: Int) -> Timecode {
        let hour = Timecode(h: hours, m: 0, s: 0, f: 0, frameRate: time.frameRate)
        return Timecode(totalFrames: max(0, time.totalFrames - hour.totalFrames),
                        frameRate: time.frameRate)
    }

    // MARK: Against a project

    /// The length of the film a source is measured against: the composition it
    /// belongs to, else the project's first. Nil when that composition has no
    /// length yet.
    public static func filmDurationSeconds(for source: DCPSubtitleSource,
                                           in project: DCPProject) -> Double? {
        let owner = (source.binding.compositionID ?? source.compositionID)
            .flatMap { id in project.compositions.first { $0.uuid == id } }
            ?? project.compositions.first
        guard let composition = owner, composition.editRate > 0 else { return nil }
        let frames = composition.reels.reduce(0) { $0 + $1.durationEditUnits }
        return frames > 0 ? Double(frames) / composition.editRate : nil
    }

    /// The finding for one of the project's sources. A source bound to a
    /// single reel is in that reel's own time, so it is judged against that
    /// reel's length — not left unjudged: placing a subtitle on a reel is
    /// exactly what binds it, and returning nothing here made the warning (and
    /// the command that fixes it) disappear the moment the subtitle was put
    /// where it would be an hour late.
    public static func detect(source: DCPSubtitleSource, track: Track,
                              in project: DCPProject) -> Finding? {
        if case .reelLocal(let compositionID, let reelIndex) = source.binding {
            guard let composition = project.compositions.first(where: { $0.uuid == compositionID }),
                  composition.reels.indices.contains(reelIndex), composition.editRate > 0
            else { return detect(in: track, filmDurationSeconds: nil) }
            let frames = composition.reels[reelIndex].durationEditUnits
            return detect(in: track,
                          filmDurationSeconds: frames > 0 ? Double(frames) / composition.editRate : nil)
        }
        return detect(in: track,
                      filmDurationSeconds: filmDurationSeconds(for: source, in: project))
    }
}
