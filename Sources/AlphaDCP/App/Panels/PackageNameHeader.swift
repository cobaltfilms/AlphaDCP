import SwiftUI
import AlphaSubDCPRead
import AlphaDCPKit

// MARK: - The package's name, at the top of the Composition pane
//
// The Package row (`PackageNameRow`) names the folder the CPLs are written
// into (#10, #39). It lived at the top of the navigator's outline of CPLs;
// with that outline gone, the Composition pane is where the window shows the
// CPLs, so the row sits at its top: the package, then its compositions —
// above the CPL tabs and above the list alike, one host for both.
//
// This only places the row. What it shows and does is `PackageNameRow`'s.

struct PackageNameHeader: View {
    @ObservedObject var model: AlphaDCPModel
    /// Observed for the whole name on hover, which the helper's fields build.
    @ObservedObject var naming: ISDCFNameModel
    /// Read when the window draws, never kept: a copy would go stale.
    let project: DCPProject

    /// Whether there is a package to name: not before the project has a
    /// CPL (the row itself shows nothing then, as the outline showed no
    /// Package section), so the pane keeps no empty band.
    static func shows(_ project: DCPProject) -> Bool {
        ExportNaming.standard(of: project) != nil
    }

    var body: some View {
        if Self.shows(project) { header }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("Package")
                .consoleLabel(9)
                .fixedSize()
            PackageNameRow(model: model, naming: naming, project: project)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        // A name longer than the pane keeps both of its ends.
        .truncationMode(.middle)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        // Its own height and no more: the reel editor below takes the rest.
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { ConsoleHeaderBackground() }
        // The whole name, wherever the row does not say more itself.
        .help(Text(verbatim: ExportNaming.packageName(project: project, naming: naming,
                                                      tracks: model.namingTracks)?.name ?? ""))
        .accessibilityIdentifier(Self.accessibilityID)
    }

    static let accessibilityID = "composition.packageName"
}
