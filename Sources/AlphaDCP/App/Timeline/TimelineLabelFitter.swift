import AppKit

// MARK: - Clip names, fitted to their clips
//
// A clip is labelled with the name the Assets bin gives its essence (#30).
// Names are long ("Feature_EN_51_reel3_final_v2") and a reel on a fitted
// feature is narrow, so a name is cut in the MIDDLE — the start says what it
// is, the end which version — and never runs past its clip into the next.
//
// The timeline redraws its labels whenever its window moves, which while
// playing with the playhead followed is every frame. A name is fitted to its
// clip's WHOLE width, which scrolling does not change (only zooming does),
// and the fitted text is kept with its measured width: a clip that keeps its
// width costs one dictionary read and no measurement at all.

/// A name as it is drawn: the text and how wide it is in the label font.
struct TimelineFittedLabel: Equatable {
    let text: String
    let width: CGFloat
    static let empty = TimelineFittedLabel(text: "", width: 0)
}

final class TimelineLabelFitter {
    let font: NSFont
    private struct Key: Hashable {
        let text: String
        let width: Int
    }
    /// Two generations: what was fitted lately, and before. A full current
    /// generation becomes the previous one, and an entry still in use is
    /// carried back on its next read — so the labels on screen are never
    /// all dropped at once in the middle of a scroll or a zoom.
    private var current: [Key: TimelineFittedLabel] = [:]
    private var previous: [Key: TimelineFittedLabel] = [:]
    static let generationSize = 256
    /// Fits computed rather than read from the cache (the tests count them).
    private(set) var computed = 0

    init(font: NSFont) {
        self.font = font
    }

    /// `text`, whole or cut in the middle, at most `width` points wide in
    /// the fitter's font; empty when not even two characters and the
    /// ellipsis fit.
    func fit(_ text: String, width: CGFloat) -> TimelineFittedLabel {
        let points = Int(width.rounded(.down))
        guard points > 0, !text.isEmpty else { return .empty }
        let key = Key(text: text, width: points)
        if let hit = current[key] { return hit }
        if let kept = previous[key] {
            store(kept, at: key)
            return kept
        }
        computed += 1
        let font = font
        let fitted = Self.middleTruncated(text, toFit: CGFloat(points)) {
            TimelineDrawing.size(of: $0, font: font).width
        }
        let label = TimelineFittedLabel(text: fitted,
                                        width: fitted.isEmpty ? 0 : TimelineDrawing.size(of: fitted, font: font).width)
        store(label, at: key)
        return label
    }

    private func store(_ label: TimelineFittedLabel, at key: Key) {
        if current.count >= Self.generationSize {
            previous = current
            current = [:]
        }
        current[key] = label
    }

    static let ellipsis = "…"

    /// The longest "start…end" of `text` that `measure` says fits `width`,
    /// keeping the start one character longer than the end when the count
    /// is odd. `text` itself when it fits; empty when fewer than two of its
    /// characters would remain.
    static func middleTruncated(_ text: String, toFit width: CGFloat,
                                measure: (String) -> CGFloat) -> String {
        if measure(text) <= width { return text }
        let characters = Array(text)
        func candidate(_ kept: Int) -> String {
            String(characters.prefix((kept + 1) / 2)) + ellipsis + String(characters.suffix(kept / 2))
        }
        // Widths grow with the characters kept: the largest count that fits.
        var low = 2, high = characters.count - 1, best: String?
        while low <= high {
            let mid = (low + high) / 2
            let text = candidate(mid)
            if measure(text) <= width {
                best = text
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return best ?? ""
    }
}
