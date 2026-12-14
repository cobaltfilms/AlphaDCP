import Foundation
import AlphaDCPKit
import AlphaSubDCPRead

extension SubtitleTimebase {
    /// The text of every cue the timeline's subtitle lane draws, one line
    /// each, in the same order as `spans(for:store:)` — derived from the same
    /// `layers`, so a block's text and its position can never belong to two
    /// different cues. Hand it to `ReelTimelineView(cueTextsForTimeline:)`.
    static func timelineTexts(for composition: DCPComposition, store: DCPProjectStore) -> [String] {
        timelineTexts(of: layers(for: composition, store: store))
    }

    /// The timeline's cue spans and their texts from ONE pass over the
    /// layers. `layers(for:store:)` resolves and re-styles every source, and
    /// the content view used to run it twice per body, once for each list.
    static func timelineCues(for composition: DCPComposition, store: DCPProjectStore)
        -> (spans: [(start: Double, end: Double)], texts: [String]) {
        let layers = layers(for: composition, store: store)
        return (timelineSpans(of: layers), timelineTexts(of: layers))
    }

    /// `spans(for:store:)`, from layers already in hand.
    static func timelineSpans(of layers: [Layer]) -> [(start: Double, end: Double)] {
        layers.flatMap { layer in
            layer.cues.map {
                (start: $0.startTime.seconds + layer.timeOffset,
                 end: $0.endTime.seconds + layer.timeOffset)
            }
        }
    }

    /// `timelineTexts(for:store:)`, from layers already in hand.
    static func timelineTexts(of layers: [Layer]) -> [String] {
        layers.flatMap { layer in
            layer.cues.map { cue in
                cue.plainText.split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .joined(separator: " ")
            }
        }
    }
}
