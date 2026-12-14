import Foundation
import AlphaSubCore
import AlphaSubDCPRead

// MARK: - Flattening subtitles onto composition time
//
// Two consumers need the same answer — the overlay on the picture, and the cue
// bars in the timeline lane — and they must agree exactly, or a subtitle will
// appear on screen at a different moment than the bar that claims to represent
// it. So the arithmetic lives here once.
//
// The wrinkle is that a DCP subtitle asset can be timed two ways:
//
//   * `.compositionTime` — cue times are already composition time.
//   * `.reelLocal`       — cue times restart at zero for each reel, so the
//                          reel's own start has to be added back.
//
// Reel-local is both the editing model (easyDCP's reel view: each reel starts
// at its own zero) AND the file encoding: ST 428-7 writes `StartTime` as the
// reel's zero and counts TimeIn/TimeOut from there, so no conversion happens
// at the package boundary in either direction (see
// doc/to-do/16-smpte-timed-text-composition-time.md for the measurement that
// settled it). Getting this wrong on a 6-reel feature puts reel 6's subtitles
// twenty minutes out, which looks like a broken player rather than a timing
// model.

public enum SubtitleTimebase {

    /// One subtitle source resolved for playback: its cues, the track that
    /// supplies default positioning, its appearance, and how far to shift it.
    public struct Layer: Identifiable {
        public let id: UUID
        public let cues: [Subtitle]
        public let track: Track?
        public let style: DCPSubtitleStyle
        public let timeOffset: Double
    }

    /// How far this source's cue times sit from composition time, or nil when
    /// the source does not belong to this composition at all.
    ///
    /// The one piece of arithmetic every consumer needs, exposed on its own
    /// because there turned out to be a third: the overlay and the timeline
    /// both went through `layers`, while the Subtitle Inspector took the raw
    /// cues and seeked to them directly. Clicking a reel-2 cue therefore
    /// landed one reel early — ten seconds, on the package this was found on —
    /// and the picture under the playhead had nothing to do with the line
    /// selected. Anything that turns a cue into a player position belongs
    /// here.
    public static func offset(for source: DCPSubtitleSource,
                              in composition: DCPComposition,
                              store: DCPProjectStore) -> Double? {
        switch source.binding {
        case .compositionTime:
            // Only include a composition-time source if it belongs to this
            // CPL at all — otherwise every CPL would show every source.
            //
            // Two ways it can belong: a reel names it (authored here), or it
            // was imported from this CPL. The imported case cannot use the
            // reel graph — see `DCPSubtitleSource.compositionID` for why
            // setting `sourceTrackID` there would change what gets exported.
            guard isBound(source.id, to: composition)
                    || source.compositionID == composition.uuid else { return nil }
            return 0
        case .reelLocal(let compositionID, let reelIndex):
            let offsets = composition.reelOffsets
            guard compositionID == composition.uuid,
                  offsets.indices.contains(reelIndex) else { return nil }
            return Double(offsets[reelIndex]) / max(composition.editRate, 1)
        }
    }

    /// Whether this source should still be DRAWN for this composition.
    ///
    /// Belonging to a composition and being on screen in it are two different
    /// questions, and only the first is arithmetic. A source the operator has
    /// removed from a reel keeps its offset — the Subtitle Inspector can still
    /// seek to its cues — but it must stop appearing over the picture.
    ///
    /// Leaving this out was a bug with two faces. Clearing a reel's subtitle
    /// dropped the asset but not the parsed cues, so they kept drawing on a
    /// reel that no longer had any; assigning a different language then drew
    /// the new track over the old one and the picture carried both at once.
    static func isVisible(_ source: DCPSubtitleSource,
                          in composition: DCPComposition) -> Bool {
        // A reel naming this source is the operator's own decision and settles
        // it, whatever the slots elsewhere look like.
        if isBound(source.id, to: composition) { return true }

        switch source.binding {
        case .reelLocal(_, let reelIndex):
            // Pinned to one reel, so the question can be asked exactly: the
            // slot must still hold the imported asset this source was parsed
            // from. Empty means cleared; claimed by another source means
            // replaced. Either way this one is a leftover.
            guard composition.reels.indices.contains(reelIndex),
                  let subtitle = composition.reels[reelIndex].subtitle else { return false }
            return subtitle.sourceTrackID == nil

        case .compositionTime:
            // Merged across the whole composition, so the same question has to
            // be asked of the composition: does it still carry a subtitle that
            // came in with the package rather than one the operator put there?
            //
            // An imported asset is one no reel claims by `sourceTrackID` — the
            // reader leaves that nil so the export planner ships the package's
            // own asset verbatim (see `DCPSubtitleSource.compositionID`). Once
            // every slot is empty or authored, these cues are no longer what
            // the CPL carries.
            return composition.reels.contains {
                $0.subtitle != nil && $0.subtitle?.sourceTrackID == nil
            }
        }
    }


    /// Convenience for a source id.
    public static func offset(forSourceID id: UUID,
                              in composition: DCPComposition,
                              store: DCPProjectStore) -> Double {
        guard let source = store.project.subtitleSources.first(where: { $0.id == id })
        else { return 0 }
        return offset(for: source, in: composition, store: store) ?? 0
    }

    /// Every subtitle bound to this composition, ready to draw.
    ///
    /// Passthrough sources (an imported MXF kept as-is) have no parsed cues, so
    /// they contribute nothing here — the timeline falls back to its presence
    /// bar for them, which is honest: we genuinely do not know where those
    /// subtitles are without unwrapping the MXF.
    public static func layers(for composition: DCPComposition,
                       store: DCPProjectStore) -> [Layer] {
        var layers: [Layer] = []

        for source in store.project.subtitleSources {
            guard let offset = self.offset(for: source, in: composition, store: store),
                  isVisible(source, in: composition)
            else { continue }

            // `exportTrack` applies the typed style back onto the track, which
            // is what the exporter sees — so the overlay shows what will
            // actually be written rather than what was last edited.
            guard let track = store.exportTrack(for: source.id) ?? store.track(for: source.id),
                  !track.subtitles.isEmpty else { continue }

            layers.append(Layer(id: source.id,
                                cues: track.subtitles,
                                track: track,
                                style: source.style,
                                timeOffset: offset))
        }
        return layers
    }

    /// The same cues as flat `(start, end)` spans in composition seconds, for
    /// the timeline lane. Derived from `layers` rather than recomputed, so the
    /// bars and the overlay can never disagree.
    public static func spans(for composition: DCPComposition,
                      store: DCPProjectStore) -> [(start: Double, end: Double)] {
        layers(for: composition, store: store).flatMap { layer in
            layer.cues.map {
                (start: $0.startTime.seconds + layer.timeOffset,
                 end: $0.endTime.seconds + layer.timeOffset)
            }
        }
    }

    /// Does any reel of this composition name the source?
    private static func isBound(_ sourceID: UUID, to composition: DCPComposition) -> Bool {
        composition.reels.contains { $0.subtitle?.sourceTrackID == sourceID }
    }
}
