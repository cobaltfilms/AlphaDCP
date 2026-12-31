import Foundation
import AlphaSubDCPRead

// MARK: - Sound against picture
//
// A reel's sound is a window over its own file, with its own entry point: the
// picture's and the sound's need not be equal, only their durations (RDD 52
// §8.2). Sliding the sound under the picture is therefore one number per
// reel — the sound's entry point — and nothing is copied or re-wrapped.
//
// The window stays inside the file: a sound can come later only by the frames
// its file holds before the window, and earlier only by those it holds after
// it. Nothing is padded with silence here.

extension DCPReelEditing {

    /// What a slip of the sound did.
    public struct SlipOutcome: Equatable, Sendable {
        public let reels: [DCPReel]
        /// Frames the sound moved against the picture; positive is later.
        /// Less than was asked for when a file ran out, zero when nothing
        /// could move.
        public let applied: Int
        /// The reels whose sound moved.
        public let moved: [Int]
    }

    /// How far the sound of these reels can move against the picture, all by
    /// the same amount: `later` frames later, `earlier` frames earlier. Nil
    /// when none of them has sound.
    public static func soundSlipRoom(_ reels: [DCPReel], indices: [Int]) -> (earlier: Int, later: Int)? {
        let sounds = Set(indices).filter { reels.indices.contains($0) }.compactMap { reels[$0].sound }
        guard !sounds.isEmpty else { return nil }
        let later = sounds.map { max(0, $0.entryPoint) }.min() ?? 0
        let earlier = sounds.map { max(0, $0.intrinsicDuration - $0.entryPoint - $0.duration) }.min() ?? 0
        return (earlier, later)
    }

    /// Slide the sound of `indices` under the picture: `frames` later
    /// (negative: earlier), every reel by the same amount so the reels stay
    /// in step with each other. The amount is cut down to what every file
    /// allows. Reels without sound are left alone.
    public static func slipSound(_ reels: [DCPReel], indices: [Int], later frames: Int) -> SlipOutcome {
        let targets = Set(indices).filter { reels.indices.contains($0) && reels[$0].sound != nil }.sorted()
        guard frames != 0, let room = soundSlipRoom(reels, indices: targets) else {
            return SlipOutcome(reels: reels, applied: 0, moved: [])
        }
        let applied = min(max(frames, -room.earlier), room.later)
        guard applied != 0 else { return SlipOutcome(reels: reels, applied: 0, moved: []) }
        var result = reels
        for index in targets {
            // Later under the picture = the window starts earlier in the file.
            result[index].sound?.entryPoint -= applied
        }
        return SlipOutcome(reels: result, applied: applied, moved: targets)
    }
}
