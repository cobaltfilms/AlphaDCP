import AppKit
import AlphaDCPKit

// MARK: - A package folder that is already there
//
// The decision is `DCPExportDestination`'s; this only asks. Two answers and
// no third: export beside the existing folder under the next free name, or
// do not export. Replacing or emptying the folder is deliberately not on
// offer — it is the operator's package, possibly the one being corrected,
// and an export is not the place to delete it from.

enum ExportDestinationAlert {

    /// Returns true to go ahead under the new names. No rename never asks.
    @MainActor
    static func confirm(_ renames: [DCPExportDestination.Rename], in directory: URL) -> Bool {
        guard let first = renames.first else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = messageText(for: first, in: directory)
        alert.informativeText = informativeText(for: renames)
        alert.addButton(withTitle: String(localized: "Export Under a New Name"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// The chosen folder is a DCP package, or inside one. Returns the folder
    /// to export into instead (beside that package), or nil to give up.
    @MainActor
    static func redirectOutOfPackage(_ package: URL) -> URL? {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "“\(package.lastPathComponent)” is a DCP package.")
        alert.informativeText = String(localized: "Exporting here would put the new package inside it. AlphaDCP can create it beside that package instead.")
        alert.addButton(withTitle: String(localized: "Export Beside It"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn ? package.deletingLastPathComponent() : nil
    }

    static func messageText(for rename: DCPExportDestination.Rename, in directory: URL) -> String {
        let name = rename.original
        let place = directory.lastPathComponent
        return rename.existsOnDisk
            ? String(localized: "A folder named “\(name)” already exists in “\(place)”.")
            : String(localized: "An export in the queue is already writing “\(name)” in “\(place)”.")
    }

    /// One line per package: a single export names its new folder, a batch of
    /// Version Files lists each one that moves.
    static func informativeText(for renames: [DCPExportDestination.Rename]) -> String {
        let lead = String(localized: "AlphaDCP does not write into an existing package folder, and nothing in it will be changed. The DCP can be exported beside it under a new name:")
        let lines = renames.map { "\($0.original)  →  \($0.replacement)" }
        return ([lead] + lines).joined(separator: "\n\n")
    }
}
