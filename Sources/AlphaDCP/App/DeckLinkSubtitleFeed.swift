import Foundation
import CoreGraphics
import AlphaSubCore
import AlphaSubUI
import AlphaDCPKit

// What the card draws over the picture.
//
// The on-screen overlay reads the composition's subtitle layers straight out of
// the store on every redraw, which a SwiftUI view can afford. The SDI compose
// path cannot: it runs on a private queue at frame rate and must never touch
// the store or the main actor. So the same layers are snapshotted here and
// handed to the controller whenever they change — never per frame.

extension AlphaDCPModel {

    /// Rebuilds the burned-in subtitle context from the composition on screen.
    ///
    /// Call after anything that changes what a projector would show: opening a
    /// composition, editing cues, changing a reel's subtitle source or its
    /// style. Cheap enough to over-call — it copies cue arrays, and cue arrays
    /// are small next to a frame.
    func refreshDeckLinkSubtitles() {
        guard let store, let composition = selectedComposition else {
            deckLink.updateSubtitleContext(DeckLinkSubtitleContext())
            return
        }

        var context = DeckLinkSubtitleContext()
        context.layers = SubtitleTimebase.layers(for: composition, store: store).map { layer in
            DeckLinkSubtitleContext.Layer(cues: layer.cues,
                                          track: layer.track,
                                          style: Self.overlayStyle(from: layer.style),
                                          timeOffset: layer.timeOffset)
        }

        // Percentages are measured against the area a projector maps. Without
        // it the overlay falls back to the whole raster, which shifts every cue
        // on a flat picture inside a 2K container.
        if let areas = pictureAreas(for: composition) {
            context.storedPictureSize = areas.stored
            context.activePictureSize = areas.active
        }

        deckLinkSubtitleRevision &+= 1
        context.revision = deckLinkSubtitleRevision
        deckLink.updateSubtitleContext(context)
    }

    /// Maps the authoring style onto the renderer's terms.
    ///
    /// The colours are AARRGGBB — alpha FIRST, the DCP metadata ordering, not
    /// Core's RRGGBBAA. Getting that backwards produces a transparent subtitle
    /// on a black background, which looks like the overlay failing rather than
    /// like a colour bug.
    static func overlayStyle(from style: DCPSubtitleStyle) -> DCPOverlayStyle {
        DCPOverlayStyle(
            fontPoints: Double(style.sizePoints ?? 42),
            isBold: style.isBold ?? false,
            fillColor: color(aarrggbb: style.colorAARRGGBB)
                ?? CGColor(red: 1, green: 1, blue: 1, alpha: 1),
            effectColor: color(aarrggbb: style.effectColorAARRGGBB)
                ?? CGColor(red: 0, green: 0, blue: 0, alpha: 1),
            effectWidth: style.effectSize ?? 1.5,
            useShadow: style.effect == .shadow)
    }

    private static func color(aarrggbb hex: String?) -> CGColor? {
        guard let hex else { return nil }
        let clean = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# \n\t\r"))
        guard let v = UInt64(clean, radix: 16) else { return nil }
        switch clean.count {
        case 8:
            return CGColor(red: CGFloat((v >> 16) & 0xFF) / 255,
                           green: CGFloat((v >> 8) & 0xFF) / 255,
                           blue: CGFloat(v & 0xFF) / 255,
                           alpha: CGFloat((v >> 24) & 0xFF) / 255)
        case 6:
            // Not produced by canonicalHex, but accepted leniently as opaque.
            return CGColor(red: CGFloat((v >> 16) & 0xFF) / 255,
                           green: CGFloat((v >> 8) & 0xFF) / 255,
                           blue: CGFloat(v & 0xFF) / 255,
                           alpha: 1)
        default:
            return nil
        }
    }
}
