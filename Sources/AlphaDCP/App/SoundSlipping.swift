import AppKit
import AlphaDCPKit

// The sound slid under the picture, as the timeline asks for it (⌥← / ⌥→,
// ⌘-drag in the SOUND lane, "Slip Sound…"): the words said to the operator
// afterwards, and the question that asks for a number of frames. The edit
// itself is `DCPProjectStore.slipSound`.

/// What to tell the operator after a slip — or why nothing moved.
enum SoundSlipMessage {

    /// `report` is what the store answered; nil when the reels asked for
    /// have no sound. `isWarning` is true when nothing changed.
    static func text(for report: DCPProjectStore.SoundSlipReport?) -> (text: String, isWarning: Bool) {
        guard let report else {
            return (String(localized: "There is no sound to slide here."), true)
        }
        guard report.applied != 0 else {
            return (report.requested > 0
                ? String(localized: "The sound can't come later: its file holds no frame before the point where the reel starts.")
                : String(localized: "The sound can't come earlier: its file holds no frame after the point where the reel ends."),
                    true)
        }
        let moved = "\(abs(report.applied))", asked = "\(abs(report.requested))"
        let earlier = "\(report.roomEarlier)", later = "\(report.roomLater)"
        // One frame is what ⌥← and ⌥→ move, and it read "Sound 1 frames later."
        var parts: [String]
        if abs(report.applied) == 1 {
            parts = [report.applied > 0 ? String(localized: "Sound 1 frame later.")
                                        : String(localized: "Sound 1 frame earlier.")]
        } else {
            parts = [report.applied > 0 ? String(localized: "Sound \(moved) frames later.")
                                        : String(localized: "Sound \(moved) frames earlier.")]
        }
        if abs(report.applied) < abs(report.requested) {
            parts.append(String(localized: "\(asked) frames were asked for: the sound file holds no more."))
        }
        if report.cutFirst {
            parts.append(String(localized: "The reel was cut at the playhead, so that the sound before it stays as it is."))
        }
        parts.append(String(localized: "Still possible: \(earlier) earlier, \(later) later."))
        return (parts.joined(separator: " "), false)
    }
}

/// "Slip Sound…": how many frames.
enum SoundSlipPrompt {

    /// The whole number of frames a typed answer stands for: "3", "+3", "-2",
    /// and "−2" with the typographic minus a French keyboard produces. Nil
    /// for anything else, an empty answer included.
    static func frames(from text: String) -> Int? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\u{2212}", with: "-")
            .replacingOccurrences(of: "\u{2013}", with: "-")
        guard !cleaned.isEmpty, cleaned.count <= 9 else { return nil }
        return Int(cleaned.hasPrefix("+") ? String(cleaned.dropFirst()) : cleaned)
    }

    /// Ask for the number of frames. Nil when the operator cancels or types
    /// something that is not a whole number (said in a second alert).
    @MainActor
    static func askFrames() -> Int? {
        let alert = NSAlert()
        alert.messageText = String(localized: "Slip Sound")
        alert.informativeText = String(localized: "Number of frames to move the sound by, under the picture. A positive number is later, a negative one earlier.")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 22))
        field.placeholderString = "0"
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Slip"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        if let frames = frames(from: field.stringValue) { return frames }
        let refusal = NSAlert()
        refusal.messageText = String(localized: "Slip Sound")
        refusal.informativeText = String(localized: "Type a whole number of frames, such as 3 or -2.")
        refusal.runModal()
        return nil
    }
}
