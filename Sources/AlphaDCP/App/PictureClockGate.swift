//
//  PictureClockGate.swift
//
//  Lets a composition's picture go up before its sound is ready.
//

import Foundation

/// What the picture of a composition follows while its sound is still being
/// read: a parked position, until the sound is in the transport.
///
/// "Play this CPL" used to show nothing until the whole soundtrack had been
/// extracted — the picture opened in a tenth of a second and then waited, for
/// a feature, many seconds on a sound file it does not need in order to show
/// one frame (GitHub issue cobaltfilms/AlphaDCP#3). The picture now attaches
/// as soon as it is open. Until the sound has loaded, the transport still
/// holds the previous composition's media (or none), so the picture is held,
/// parked, at the position the sound will be loaded at, and the transport's
/// Play is disabled (`AlphaDCPModel.isWaitingForSound`).
///
/// Released, the picture follows the transport, in three cases:
///
///   * the sound is in the transport and the clock has reached the held
///     position (`follow(when:within:timeout:)`), so the display loop never
///     reads the zero a freshly replaced item reports before its seek lands
///     and takes it for a jump to the first frame;
///   * the sound could not be read, or the composition has none: the picture
///     then follows whatever the transport holds — possibly the previous
///     composition's media — exactly as it did when the picture came second;
///   * the open was cancelled (another composition, Stop).
///
/// Read from the display loop's queue, written from the main actor.
final class PictureClockGate: @unchecked Sendable {
    private let lock = NSLock()
    private var held: Double?

    /// - Parameter seconds: where the picture parks until released.
    init(heldAt seconds: Double) {
        held = max(0, seconds.isFinite ? seconds : 0)
    }

    /// The parked position, or nil once the picture follows the transport.
    var heldTime: Double? { lock.withLock { held } }

    /// Follow the transport's clock from now on.
    func follow() { lock.withLock { held = nil } }

    /// Follow the transport once its clock reads within `tolerance` of the
    /// held position, or after `timeout` whatever it reads, so the picture can
    /// never stay parked. Returns at once if already released.
    func follow(when live: () -> Double?, within tolerance: Double, timeout: TimeInterval) async {
        let deadline = Date().addingTimeInterval(max(0, timeout))
        while let held = heldTime {
            if let now = live(), now.isFinite, abs(now - held) <= tolerance { break }
            if Date() >= deadline { break }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        follow()
    }

    /// The clock the picture reads: parked and not advancing while held,
    /// otherwise whatever `live` says.
    func clock(_ live: () -> (time: Double, isPlaying: Bool)) -> (time: Double, isPlaying: Bool) {
        if let held = heldTime { return (held, false) }
        return live()
    }
}
