import Foundation

/// A composition's durations are counted in edit units, and a DCP's edit rate
/// is its picture rate: one edit unit is one frame. The reel editor showed the
/// count as "eu", a unit nobody outside a CPL says. It is shown in frames
/// now, or as timecode at the edit rate, at a click.
public enum EditUnitDuration {

    /// `HH:MM:SS:FF` for `editUnits` frames at `editRate` frames per second
    /// (rounded to a whole rate: a DCP's edit rates are whole numbers).
    public static func timecode(editUnits: Int, editRate: Double) -> String {
        let fps = max(1, Int(editRate.rounded()))
        let units = max(0, editUnits)
        let f = units % fps
        let totalSeconds = units / fps
        return String(format: "%02d:%02d:%02d:%02d",
                      totalSeconds / 3600, (totalSeconds / 60) % 60, totalSeconds % 60, f)
    }
}
