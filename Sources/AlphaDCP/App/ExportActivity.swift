import Foundation

// MARK: - Keeping an export on the performance cores
//
// macOS puts an app whose window is out of sight into App Nap unless the app
// says it is busy: every thread of the process, and every child it spawns,
// drops to the background band, which the scheduler keeps on the efficiency
// cores. A feature's export runs for an hour with the operator doing
// something else, so that is exactly when it happened — Activity Monitor
// showed the four efficiency cores pegged, the ten performance cores idle,
// and grk_compress inheriting the throttle from the app (2026-10-04).
//
// `beginActivity` is the declaration that prevents it. The token must be
// kept and ended; dropping it ends nothing.

enum ExportActivity {
    /// Declare an export in progress. End it with `end` when the job is
    /// finished, failed, or cancelled.
    static func begin(_ reason: String) -> NSObjectProtocol {
        ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled,
                      .automaticTerminationDisabled, .suddenTerminationDisabled],
            reason: reason)
    }

    static func end(_ token: NSObjectProtocol) {
        ProcessInfo.processInfo.endActivity(token)
    }
}
