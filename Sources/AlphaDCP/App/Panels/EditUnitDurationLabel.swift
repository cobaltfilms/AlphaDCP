import SwiftUI
import AlphaDCPKit

/// A duration in edit units: frames, or timecode at the edit rate. A
/// click switches every duration on screen, and the choice is remembered.
struct EditUnitDurationLabel: View {
    static let showsTimecodeKey = "alphadcp.durationsAsTimecode"

    let editUnits: Int
    let editRate: Double
    @AppStorage(EditUnitDurationLabel.showsTimecodeKey) private var showsTimecode = false

    var body: some View {
        Text(verbatim: text)
            .monospacedDigit()
            .contentShape(Rectangle())
            .onTapGesture { showsTimecode.toggle() }
            .help(showsTimecode
                  ? String(localized: "Click to show the duration in frames")
                  : String(localized: "Click to show the duration as timecode"))
    }

    private var text: String {
        guard showsTimecode, editRate > 0 else {
            return String(localized: "\(editUnits) frames")
        }
        return EditUnitDuration.timecode(editUnits: editUnits, editRate: editRate)
    }
}
