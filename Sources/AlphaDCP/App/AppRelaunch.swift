import Foundation

// MARK: - Relaunch: the questions before the new copy
//
// Settings ▸ General ▸ Relaunch (after a change of language) started a new
// copy and then asked the running one to quit. Quit asks — an export that is
// not finished, unsaved changes — and an answer of "Keep Exporting" or
// "Cancel" left both copies running, the second on the same preferences and
// the same caches. With a sheet open on the main window AppKit does not even
// pass the quit on, so it always did.
//
// The order is the fix: ask, and only then start the copy and go.

struct AppRelaunch {
    /// What Quit would ask. False: nothing happens.
    var confirm: () -> Bool
    /// Take down the sheets that would make AppKit drop the quit.
    var endSheets: () -> Void
    /// Start the new copy.
    var launchCopy: () -> Void
    /// Quit this one, without asking again.
    var quit: () -> Void

    func run() {
        guard confirm() else { return }
        endSheets()
        launchCopy()
        quit()
    }
}
