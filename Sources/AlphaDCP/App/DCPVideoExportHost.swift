import SwiftUI
import AlphaSubCore
import AlphaSubUI
import AlphaSubDCPRead
import AlphaSubVideoExport
import AlphaDCPKit

// MARK: - AlphaDCP's Export Video window
//
// The window and its queue are shared with AlphaSUB. This is the part that is
// not: turning a DCP project into the snapshot an export job needs.
//
// The deliverable this produces is a REFERENCE file — a ProRes master or an
// MP4 for someone who cannot run a DCP — not a replacement for the package.
// AlphaDCP still authors the DCP; this is the thing you send the director.

struct DCPVideoExportHost: View {
    @ObservedObject var model: AlphaDCPModel

    var body: some View {
        VideoExportWindow(
            // Cinema mastering has no use for a 9:16 raster, and a TikTok
            // preset in this sidebar is noise. The catalogue is not forked —
            // just filtered where it is shown.
            excludesVerticalPresets: true,
            input: { model.videoExportInput })
    }
}

extension AlphaDCPModel {

    /// The open DCP project, as an export job needs to see it.
    ///
    /// A snapshot taken when the operator presses the button: a queued job may
    /// not run for ten minutes, and it must export the composition that was on
    /// screen rather than whatever the reel editor has become since.
    var videoExportInput: VideoExportInput {
        guard let store else { return VideoExportInput() }
        let composition = store.project.compositions.first
        var input = VideoExportInput(
            dcpComposition: composition,
            // Every CPL, so a package holding a feature and its trailer lets
            // the operator say which one they meant.
            dcpCompositions: store.project.compositions,
            // For a DCP the "media" is the extracted audio WAV: the picture is
            // decoded from JPEG2000 at export time and never lives in a
            // playable file. nil is fine — the export path extracts it.
            mediaURL: composition.flatMap { DCPMediaExtractor.cachedAudioURL(for: $0) },
            tracks: exportableTracks(from: store),
            appearance: SubtitleAppearance(),
            display: SubtitleDisplaySettings(),
            activeInsets: PlayerMath.ActivePictureInsets(),
            timecodeOffset: 0,
            appearanceByTrackID: appearances(from: store),
            dcpOverlayStyleByTrackID: overlayStyles(from: store),
            storedPictureSize: pictureAreas(for: composition)?.stored,
            activePictureSize: pictureAreas(for: composition)?.active)
        input.dcpSoundIsRouted = AlphaDCPModel.soundIsStillRouted(in: store.project)
        return input
    }

    /// True when the project's sound came in as files routed channel by
    /// channel (Import Audio): what the reels point at are those files, in
    /// their own channel order, and the DCP's order exists only once the
    /// package is written. Export Video then offers the stereo mix only —
    /// six channels taken as they come would be called a 5.1 without being
    /// known to be one.
    static func soundIsStillRouted(in project: DCPProject) -> Bool {
        project.audioRouting != nil
    }


    /// The look the PLAYER draws each source with, handed to the export so the
    /// two cannot drift. Same mapping, same style object — not a second
    /// interpretation of the same DCP fields.
    private func overlayStyles(from store: DCPProjectStore) -> [UUID: DCPOverlayStyle] {
        var out: [UUID: DCPOverlayStyle] = [:]
        for source in store.project.subtitleSources {
            guard let track = store.track(for: source.id) else { continue }
            out[track.id] = AlphaDCPModel.overlayStyle(from: source.style)
        }
        return out
    }

    /// Each subtitle source's own look, as the renderer measures it.
    ///
    /// A DCP font `Size` is points against the 792-point virtual screen the
    /// subtitle specs define (11 inches at 72 points), NOT pixels of the
    /// output raster. Copying 40 into a renderer whose reference frame is
    /// 1080 lines draws the text about 27% too small — the bug AlphaSUB's
    /// preview once had. `ImportedAppearance` owns that
    /// conversion, so this maps the project's style onto its value-based entry
    /// point rather than repeating the arithmetic and inevitably disagreeing
    /// with the preview.
    private func appearances(from store: DCPProjectStore) -> [UUID: SubtitleAppearance] {
        var out: [UUID: SubtitleAppearance] = [:]
        for source in store.project.subtitleSources {
            guard let track = store.track(for: source.id) else { continue }
            let style = source.style
            let attributes = ImportedAppearance.DCPFontAttributes(
                colorAARRGGBB: style.colorAARRGGBB,
                sizePoints: style.sizePoints.map(Double.init),
                isBold: style.isBold,
                effect: style.effect?.rawValue,
                effectSize: style.effectSize,
                effectColorAARRGGBB: style.effectColorAARRGGBB,
                fontReferences: [style.fontID, style.fontURI, style.fontURN].compactMap { $0 })
            // A source that declares nothing keeps the default look rather
            // than being reset to it field by field.
            guard attributes.declaresAnything else { continue }
            out[track.id] = ImportedAppearance.appearance(dcp: attributes)
        }
        return out
    }

    /// Every subtitle source whose cues are actually in memory, in the order
    /// the project lists them.
    ///
    /// A passthrough source — an MXF handed straight to the package without
    /// ever being parsed — has no cues to burn in, so it is left out rather
    /// than offered as an empty track the operator would pick and get nothing
    /// from.
    private func exportableTracks(from store: DCPProjectStore) -> [Track] {
        store.project.subtitleSources.compactMap { source in
            guard var track = store.track(for: source.id) else { return nil }
            guard !track.subtitles.isEmpty else { return nil }
            // The pool's name is what the operator sees everywhere else in
            // AlphaDCP; the track's own name is usually "DCP SMPTE Import".
            track.name = source.name
            return track
        }
    }

    /// Whether Export Video can do anything: a composition with picture, or an
    /// extracted WAV to encode against.
    var canExportVideo: Bool {
        videoExportInput.isExportable
    }
}
