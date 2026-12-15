import Foundation
import AlphaDCPKit

// MARK: - Editing a sound asset's channels (#18)
//
// There is ONE editor for which file feeds which channel and what the layout
// is: Import Audio (AudioImportSheet). It is reached from a right-click on a
// row of the Assets bin and from that row's Inspect panel, for the row
// clicked, and what it can do depends on what the row is:
//
//   * a SOUND SOURCE — WAVs (or a video's sound) linked to the project and
//     wrapped at export — reopens on its own routing; saving keeps its id, so
//     every reel it is on follows (`AlphaDCPModel.editSoundSource`).
//   * a loose WAV in Assets has no channel configuration yet: it gets one by
//     becoming a sound source, through the same sheet opened with the file
//     ("Import as Sound Asset…").
//   * a SOUND TRACK FILE (MXF) is already wrapped: its channels and their
//     labels are inside it, and AlphaDCP does not re-channel a track file.
//     Unwrap Essence… gives its WAV back, to import again with another layout.

enum SoundChannelEditing: Equatable {
    /// Reopen Import Audio on this sound source.
    case editSource(UUID)
    /// Open Import Audio with this loose WAV.
    case importWAV(UUID)
    /// A wrapped sound track file: nothing to edit here.
    case wrappedTrackFile
    /// Not sound at all; the entry is not offered.
    case notSound

    /// What the entry does for the bin row `id`.
    @MainActor
    static func forBinItem(_ id: UUID, in store: DCPProjectStore) -> SoundChannelEditing {
        if store.soundSource(id) != nil { return .editSource(id) }
        guard let asset = store.project.assetPool.asset(id: id), asset.kind == .sound else { return .notSound }
        // `canPlaceOnReel` is the pool's own word for "a track file, not a
        // routing source".
        return asset.canPlaceOnReel ? .wrappedTrackFile : .importWAV(id)
    }

    /// The entry can be chosen: it opens the editor.
    var isEnabled: Bool {
        switch self {
        case .editSource, .importWAV: return true
        case .wrappedTrackFile, .notSound: return false
        }
    }
}

extension AlphaDCPModel {
    /// Edit Audio Channels… / Import as Sound Asset… from a Bin row or its
    /// Inspect panel: the one Import Audio editor, opened on what `id` is.
    /// Returns what was done, so a caller (and a test) knows whether the
    /// sheet opened.
    @discardableResult
    func editChannels(of id: UUID) -> SoundChannelEditing {
        guard let store else { return .notSound }
        let editing = SoundChannelEditing.forBinItem(id, in: store)
        switch editing {
        case .editSource(let source):
            editSoundSource(source)
        case .importWAV(let asset):
            if let wav = store.project.assetPool.asset(id: asset) { importSound(of: wav) }
        case .wrappedTrackFile, .notSound:
            break
        }
        return editing
    }
}
