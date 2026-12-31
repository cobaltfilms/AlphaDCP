import Foundation
import AppKit
import AlphaSubJ2K
import AlphaDCPKit

// MARK: - Linking a video into the project
//
// Import Video records a video file and how it is to be made into picture —
// colour, crop, DCI shape, frame-rate handling — and, when the file carries
// sound, that sound as a sound source. Nothing is encoded: each reel the video
// is placed on gets its picture track file when the DCP is exported
// (DCPSourceMaterializer), in the export's own job.
//
// It used to transcode on the spot, into a file the operator had to name, on
// a queue that was only visible in the Export window. The encode is hours for
// a feature, and the operator had not decided anything that needed it yet.

extension AlphaDCPModel {

    /// `source` is the file the sheet opens with — Import Video… passes the
    /// video it was given; the File menu passes nothing and the sheet asks.
    /// `target` is the reel an Import Video… from a picture slot came from.
    func createPictureFromVideo(source: URL? = nil, placingOn target: ReelPlacementTarget? = nil) {
        pendingVideoToDCPURL = source
        pendingPictureTarget = target
        editingPictureSource = nil
        showingVideoToDCP = true
    }

    /// Re-open a linked video's settings. Nothing was encoded, so changing
    /// them costs nothing now and changes what the next export makes.
    func editPictureSource(_ id: UUID) {
        guard let source = store?.pictureSource(id) else { return }
        pendingVideoToDCPURL = URL(fileURLWithPath: source.path)
        pendingPictureTarget = nil
        editingPictureSource = source
        showingVideoToDCP = true
    }

    /// The composition the sheet's picture will play in — the one a picture
    /// slot's Import Video… came from, else the one on screen.
    var videoImportRate: Int {
        let composition = pendingPictureTarget.flatMap { store?.project.composition($0.compositionID) }
            ?? selectedComposition ?? store?.project.compositions.first
        guard let composition, composition.editRateDen == 1 else { return composition?.editRateNum ?? defaultEditRate }
        return composition.editRateNum
    }

    /// Import Video's Import (or Save, when editing).
    func importVideo(_ result: VideoImport) {
        guard let store else { return }
        let target = pendingPictureTarget
        let editing = editingPictureSource != nil
        cancelVideoImport()
        store.snapshotForUndo()

        if editing {
            store.updatePictureSource(result.picture)
            markDirty()
            show(String(localized: "“\(result.picture.name)” will be encoded with these settings when the DCP is exported."),
                 duration: 8)
            return
        }

        store.addPictureSource(result.picture)
        var soundName: String?
        if let routing = result.sound, let sound = DCPSoundSource(routing: routing) {
            store.addSoundSource(sound)
            soundName = sound.name
            // The layout is the package's; the files live in the source.
            var layout = routing
            layout.assignments = [:]
            store.setAudioRouting(layout)
            if let target {
                store.placeSoundSource(sound.id, onReel: target.reelIndex, of: target.compositionID)
            }
        }
        if let target {
            store.placePictureSource(result.picture.id, onReel: target.reelIndex, of: target.compositionID)
        }
        markDirty()
        syncPlaybackTimebase(boundaries: document?.dcpReelBoundaries ?? [])
        // Placed on a reel: the player takes what the CPL plays now.
        if let target { reloadCompositionPlaybackIfPlaying(target.compositionID) }

        let name = result.picture.name
        switch (target, soundName) {
        case (let target?, _):
            let reel = "\(target.reelIndex + 1)"
            show(soundName == nil
                 ? String(localized: "“\(name)” is in Assets and on reel \(reel). It is encoded when the DCP is exported.")
                 : String(localized: "“\(name)” — picture and sound — is in Assets and on reel \(reel). Both are made when the DCP is exported."),
                 duration: 8)
        case (nil, .some):
            show(String(localized: "“\(name)” — picture and sound — is in Assets. Place them on the reels they belong to; both are made when the DCP is exported."),
                 duration: 8)
        case (nil, nil):
            show(String(localized: "“\(name)” is in Assets. Place it on the reels it belongs to; it is encoded when the DCP is exported."),
                 duration: 8)
        }
    }

    func cancelVideoImport() {
        showingVideoToDCP = false
        pendingVideoToDCPURL = nil
        pendingPictureTarget = nil
        editingPictureSource = nil
    }
}
