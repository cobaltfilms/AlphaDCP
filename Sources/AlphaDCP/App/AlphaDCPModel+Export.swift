import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubFormats
import AlphaSubDCPNaming
import AlphaSubDCPPlayback
import AlphaSubVideo
import Combine
import AlphaDCPKit
import AlphaDCPValidation
import AlphaSubUI
import AlphaSubRender

// MARK: - AlphaDCPModel: exporting a package
//
// Split out of AlphaDCPApp.swift, which had grown into a second god object.
// Holds the export command itself — planning, the blocker confirmation, the
// destination panel and the off-main write — plus the derived state the UI
// gates on. The stored progress/warning properties stay in the class body,
// because Swift does not allow stored properties in an extension.

extension AlphaDCPModel {

    var isExporting: Bool { exportProgress != nil }

    var canExport: Bool {
        guard let project = store?.project, !isExporting else { return false }
        return !project.compositions.isEmpty
    }

    func exportPackage() {
        commitPendingEdits()
        guard let store else { return }

        // Plan first, and fail before asking for a destination — there is no
        // point making someone pick a folder for an export that cannot happen.
        // The name the main window shows (`DCPPackageName.resolve`).
        let packageName = self.packageName?.name
            ?? DCPExportPlanner.packageName(of: store.project)
        let planResult = DCPExportPlanner.plan(project: store.project,
                                               tracks: store.allTracks(),
                                               packageName: packageName)

        let plan: DCPExportPlanner.Plan
        switch planResult {
        case .success(let value): plan = value
        case .failure(let error):
            // A rate mismatch is a list of reels to go and fix, and a message
            // that fades after eight seconds is not where that belongs.
            if case .frameRateMismatch(let details) = error {
                ExportBlockerAlert.refuse(details, advice: ExportBlockerAlert.rewrapAdvice)
            } else {
                warn(Self.describe(error), duration: 8)
            }
            return
        }

        // Things a validator will call errors, said BEFORE the write rather
        // than found in a QC report afterwards. Asking here — ahead of the
        // destination panel — is the difference between fixing a cue and
        // re-exporting a finished package.
        guard plan.refusals.isEmpty else {
            ExportBlockerAlert.refuse(plan.refusals)
            return
        }
        guard ExportBlockerAlert.confirm(plan.blockers) else { return }

        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Export Here")
        panel.message = String(localized: "Choose where to write “\(packageName)”.")
        guard panel.runModal() == .OK, let directory = panel.url else { return }

        exportProgress = 0
        exportStage = String(localized: "Preparing…")
        exportWarnings = plan.warnings
        lastExportURL = nil
        dismissMessage()

        // Off the main thread: writing a package hashes and copies essence, and
        // for a real feature that is minutes, not milliseconds.
        // Same reason as the authoring panel: an encrypted source can only be
        // rewrapped by something that can decrypt it.
        var request = plan.request
        request.sourceContentKeys = contentKeysHex
        request.keyDestinations = DCPKeyFileSettings.shared.destinations
        // A chosen key destination that cannot be written is said before any
        // essence is, and Stop ends the export there.
        let stopped = DCPJobQueue.Cancellation()
        let keyQuestion = KeyDestinationQuestion.Asker(stop: { stopped.cancel() })
        request.isCancelled = { stopped.isCancelled }
        request.keyDestinationProblems = { keyQuestion.tell($0) }

        // The writer's progress callback fires PER FRAME, and both properties
        // it sets are published on the model — so an unthrottled export
        // invalidated every view bound to the model hundreds of times a second
        // and the app spent the export in layout. The job queue coalesces to
        // ~10 Hz for exactly this reason; this path is the one that did not.
        let throttle = DCPJobQueue.ProgressThrottle()

        Task.detached(priority: .userInitiated) {
            let activity = ExportActivity.begin(packageName)
            defer { ExportActivity.end(activity) }
            do {
                let result = try DCPPackageWriter.write(request, into: directory) { stage, fraction in
                    guard throttle.admit(stage, fraction) else { return }
                    Task { @MainActor in
                        self.exportStage = stage
                        self.exportProgress = fraction
                    }
                }
                await MainActor.run {
                    self.exportProgress = nil
                    self.exportStage = nil
                    // Planner and writer warnings are both real; concatenate
                    // rather than letting the writer's overwrite the planner's.
                    self.exportWarnings = plan.warnings + result.warnings
                    self.lastExportURL = result.packageURL
                    // Nothing else on screen records this export's outcome (the
                    // export queue lists only the Export window's jobs), and it
                    // ends while the operator is elsewhere: kept until clicked.
                    self.showUntilDismissed(String(localized: "Exported to \(result.packageURL.lastPathComponent)."))
                }
            } catch is CancellationError {
                await MainActor.run {
                    self.exportProgress = nil
                    self.exportStage = nil
                    self.show(String(localized: "The export was stopped before anything was written."))
                }
            } catch {
                await MainActor.run {
                    self.exportProgress = nil
                    self.exportStage = nil
                    // The writer's own sentence: it names the package folder
                    // or key files left on disk, when there are any.
                    self.warnUntilDismissed(error.localizedDescription)
                }
            }
        }
    }

    func revealLastExport() {
        guard let url = lastExportURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private static func describe(_ error: DCPExportPlanner.PlanError) -> String {
        switch error {
        case .noCompositions:
            return String(localized: "This project has no CPL to export. Import a DCP first.")
        case .compositionHasNoReels(let index):
            return String(localized: "CPL \(index + 1) has no reels, so there is nothing to write.")
        case .frameRateMismatch(let details):
            return details.joined(separator: "\n")
        }
    }
}
