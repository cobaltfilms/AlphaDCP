import Foundation

// MARK: - What an export step is doing, in words
//
// A feature's picture encode runs for the better part of an hour, and the
// queue row showed only "Reel 1 picture from “X”" and a bar. The operator
// asked what was going on (2026-10-04): which frame, how fast, how long to
// go. This turns a step's counts into that line.

public final class ExportPace: @unchecked Sendable {
    private let lock = NSLock()
    private var lastSampleTime = Date()
    private var lastSampleDone = 0
    /// Frames per second over the last window, smoothed a little so the
    /// figure does not flicker with the encoder's queue.
    private var rate: Double?

    public init() {}

    /// Note progress and say where it stands: "frame 1,360 of 150,117 ·
    /// 24.0 fps · about 1 h 43 min left". Rate and remaining time appear
    /// once a few seconds of work have been measured.
    public func describe(unit: Unit, done: Int, total: Int) -> String {
        // The encoder's workers report from several threads at once.
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        let window = now.timeIntervalSince(lastSampleTime)
        if window >= 3, done > lastSampleDone {
            let instant = Double(done - lastSampleDone) / window
            rate = rate.map { $0 * 0.5 + instant * 0.5 } ?? instant
            lastSampleTime = now
            lastSampleDone = done
        }
        let countText = Self.counted(unit: unit, done: done, total: total)
        guard let rate, rate > 0, total > done else { return countText }
        let remaining = Double(total - done) / rate
        let fps = String(format: "%.1f", rate)
        let left = Self.duration(remaining)
        return String(localized: "\(countText) · \(fps) fps · about \(left) left")
    }

    public enum Unit {
        case frames
    }

    static func counted(unit: Unit, done: Int, total: Int) -> String {
        let d = Self.grouped(done)
        let t = Self.grouped(total)
        switch unit {
        case .frames:
            return String(localized: "frame \(d) of \(t)")
        }
    }

    static func grouped(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    /// "1 h 43 min", "12 min", "40 s" — in the user's language.
    static func duration(_ seconds: Double) -> String {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 2
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute]
            : seconds >= 60 ? [.minute] : [.second]
        return formatter.string(from: max(1, seconds)) ?? ""
    }
}
