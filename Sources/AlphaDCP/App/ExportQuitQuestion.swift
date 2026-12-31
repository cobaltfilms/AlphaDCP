import AppKit

// MARK: - Quitting while packages are being written
//
// Quit asked about unsaved changes and about nothing else. With an export
// running it went straight ahead: the frames encoded so far are swept at the
// next launch, the queue is not kept, and a feature that had been encoding
// for an hour has to be started again. Seen on 2026-12-30, when a copy of the
// app quit ten minutes into a feature-length export without a word.
//
// What there is to lose is the queue's to say and the app delegate's to ask —
// before the question about unsaved changes, because whoever stays for the
// export is not leaving and has nothing to decide about saving yet.

struct ExportQuitQuestion: Equatable {

    /// The package being written, under the title its row has in the queue.
    var running: String?
    /// The exports waiting behind it, or waiting on a paused queue.
    var waiting: Int

    /// Nil when quitting loses no export: nothing is being written and
    /// nothing waits. A job that is being cancelled has nothing left to lose,
    /// and a finished one is on disk.
    init?(jobs: [DCPJobQueue.Job]) {
        let running = jobs.first { $0.state == .running }
        let waiting = jobs.filter { $0.state == .waiting }.count
        guard running != nil || waiting > 0 else { return nil }
        self.running = running?.title
        self.waiting = waiting
    }

    var messageText: String {
        running != nil
            ? String(localized: "An export is still running. Quit anyway?")
            : String(localized: "Exports are still waiting. Quit anyway?")
    }

    var informativeText: String {
        // The count is handed over as text, so the sentence has one form in
        // every language and no plural to agree with.
        let waitingText = "\(waiting)"
        guard let running else {
            return String(localized: "Exports waiting in the queue: \(waitingText). If you quit, they are not written.")
        }
        let lost = String(localized: "“\(running)” is not finished. If you quit, it stops and has to be exported again from the start.")
        guard waiting > 0 else { return lost }
        return lost + " " + String(localized: "Exports waiting behind it: \(waitingText).")
    }

    /// True to quit. Staying is the default button: the answer nobody reads
    /// must not be the one that throws the export away.
    @MainActor
    func ask() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = messageText
        alert.informativeText = informativeText
        alert.addButton(withTitle: String(localized: "Keep Exporting"))
        let quit = alert.addButton(withTitle: String(localized: "Quit"))
        quit.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
}
