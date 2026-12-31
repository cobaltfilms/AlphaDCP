import AppKit

// MARK: - Saying it before the package is written
//
// Some things a validator calls errors are knowable from the plan alone — a
// subtitle running past the end of its reel, say. Finding one in a QC report
// costs a finished package, a validation pass and a re-export, for a cue that
// is usually a few frames long.
//
// So they are put in front of the operator BEFORE the destination is chosen,
// as a confirmation rather than a refusal. An overshoot of two frames on a
// reel nobody will re-cut is their call to make, and an app that simply
// refuses gets worked around. What it must not do is stay quiet.
//
// Both export paths use this — `AlphaDCPModel.exportPackage` and the DCP
// authoring panel, which builds its own requests and has diverged from the
// planner before.

enum ExportBlockerAlert {

    /// Returns true to go ahead. An empty list never interrupts.
    @MainActor
    static func confirm(_ blockers: [String]) -> Bool {
        guard !blockers.isEmpty else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = blockers.count == 1
            ? String(localized: "This package has a problem a validator will report as an error.")
            : String(localized: "This package has \(blockers.count) problems a validator will report as errors.")
        alert.informativeText = blockers.joined(separator: "\n\n")
        alert.addButton(withTitle: String(localized: "Export Anyway"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Ask before writing a package that leaves a reel's own subtitle behind.
    ///
    /// Returns true to go ahead. Cancel is the default button: this used to be
    /// one orange line under a green "QC passed", on a package that had lost
    /// its subtitles, and the answer nobody reads must not be "yes".
    @MainActor
    static func confirmLeavingSubtitlesOut(_ reasons: [String]) -> Bool {
        guard !reasons.isEmpty else { return true }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = String(localized: "This export would leave subtitles out of the package.")
        alert.informativeText = reasons.joined(separator: "\n\n")
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Export Without Them"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    ///
    /// Reserved for what no later choice can repair. A subtitle overrunning
    /// its reel is the operator's call — the cue is theirs to keep. Essence
    /// running at a rate the CPL does not state is not a call anyone can make:
    /// every reel Duration in that CPL counts units the essence does not have,
    /// so "export anyway" could only produce a package that is wrong in a way
    /// no projector will forgive.
    ///
    /// `advice` is what to do about it, said once under the reasons. Only a
    /// rate mismatch has one of its own (`rewrapAdvice`): it used to be added
    /// to every refusal, and "re-wrap the asset" under "an InterOp package
    /// cannot be encrypted" answered a question nobody had asked.
    @MainActor
    static func refuse(_ reasons: [String], advice: String? = nil) {
        guard !reasons.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = String(localized: "This package cannot be exported.")
        alert.informativeText = (reasons + [advice].compactMap { $0 }).joined(separator: "\n\n")
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }

    /// What to do about essence wrapped at a rate the CPL does not state.
    static var rewrapAdvice: String {
        String(localized: "Re-wrap the asset at the composition's rate, or change the composition to match it.")
    }
}
