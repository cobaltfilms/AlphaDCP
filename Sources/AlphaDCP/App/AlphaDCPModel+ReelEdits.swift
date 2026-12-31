import Foundation

extension AlphaDCPModel {

    /// After a timeline edit that changes what a composition plays — a part
    /// deleted, reels removed, the sound slid under the picture.
    ///
    /// The player holds the reels as they were when it opened them. Given the
    /// new timebase alone it went on showing the picture and playing the sound
    /// of the composition before the edit: a deleted leader was still there in
    /// the viewer, against a timeline that no longer had it. So the
    /// composition is opened again, as after an undo
    /// (`reloadCompositionPlaybackIfPlaying`: only when it is the one in the
    /// player, at the same playhead).
    func followReelEdit(of compositionID: UUID) {
        markDirty()
        syncPlaybackTimebase(boundaries: document?.dcpReelBoundaries ?? [])
        reloadCompositionPlaybackIfPlaying(compositionID)
    }
}
