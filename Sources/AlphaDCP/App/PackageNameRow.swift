import SwiftUI
import AlphaSubCore
import AlphaSubDCPRead
import AlphaDCPKit

// MARK: - The package's name, in the main window
//
// At the top of the Compositions outline, above the CPLs it holds: the outline
// is where the window already shows what the package contains, so the folder
// they will be written into is named there, before any export (#10, #39). It
// used to appear only in the Export window's destination prompt — after
// everything had been decided.
//
// With one CPL the field shows that CPL's name and says it follows it; typing
// gives the package a name of its own, and "Use the CPL's name" goes back. With
// several CPLs it is the package's own name. The tag beside it opens the
// naming helper on this name and writes the result here.

struct PackageNameRow: View {
    @ObservedObject var model: AlphaDCPModel
    /// Observed because the name is built from the helper's fields.
    @ObservedObject var naming: ISDCFNameModel
    let project: DCPProject

    @StateObject private var draft = TitleDraft()
    @FocusState private var focused: Bool
    /// The name the package had while it followed its one CPL, when a second
    /// CPL changed it — said under the field until the package is one CPL
    /// again or is given a name (`DCPPackageName.nameBeforeSecondCPL`).
    @State private var nameBeforeSecondCPL: String?

    private var resolution: DCPPackageName.Resolution? {
        ExportNaming.packageName(project: project, naming: naming, tracks: model.namingTracks)
    }

    /// What the name depends on that the helper reads as the Export window
    /// opens: the first CPL's name, the project's version and frame rate.
    private var preparationKey: String {
        let first = project.compositions.first
        return "\(first?.title ?? "")|\(project.cplMetadata.versionNumber)|\(first?.editRateNum ?? 0)"
    }

    var body: some View {
        if let resolution {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "shippingbox")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    // One line, cut in the middle: the row is a narrow
                    // column in one window layout and a wide pane in
                    // another, and the switch beside it must stay on it.
                    // The whole name is in the tooltip.
                    TextField("Package name", text: $draft.text,
                              prompt: NamingPlaceholder.text(resolution.name))
                        .textFieldStyle(.plain)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(minWidth: 40, maxWidth: .infinity)
                        .layoutPriority(-1)
                        .focused($focused)
                        .onSubmit(finishTyping)
                        .help(resolution.name + "\n\n"
                              + String(localized: "The package folder's name, as the export writes it. Type to give the package a name of its own."))
                    PackageTypeSwitch(selection: $naming.packageType,
                                      allowsVersionFile: project.canBeVersionFile)
                        .controlSize(.small)
                    NamingHelperButton(help: String(localized: "Name the package with the naming helper — the name it builds is written here.")) {
                        finishTyping()
                        model.openNamingHelper(for: .package)
                    }
                    .disabled(!model.canOpenNamingHelper)
                }
                HStack(spacing: 6) {
                    Text(status(of: resolution))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .help(statusHelp(of: resolution))
                    Spacer(minLength: 0)
                    if resolution.origin == .explicit, project.compositions.count == 1 {
                        Button(String(localized: "Use the CPL's name")) {
                            model.followCPLName()
                        }
                        .buttonStyle(.link)
                        .font(.caption2)
                        .help(String(localized: "Name the package after its CPL again, and follow it when the CPL is renamed."))
                    }
                }
                .padding(.leading, 20)
                if let was = nameBeforeSecondCPL, resolution.origin == .combined {
                    Text("Several CPLs now: no longer the CPL's name, “\(was)”.")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                        .padding(.leading, 20)
                        .help(String(localized: "The package followed its one CPL's name until a second CPL was added. Type a name here to choose the package's own."))
                }
            }
            .padding(.vertical, 2)
            .onAppear {
                model.prepareNamingForExport()
                start(fieldText)
            }
            .onChange(of: preparationKey) { _, _ in model.prepareNamingForExport() }
            .onChange(of: fieldText) { _, text in
                draft.projectTitleChanged(to: text, for: NamingTarget.packageDraftID)
            }
            .onChange(of: resolution) { before, after in
                if let was = DCPPackageName.nameBeforeSecondCPL(was: before, now: after) {
                    nameBeforeSecondCPL = was
                } else if after.origin != .combined {
                    nameBeforeSecondCPL = nil
                }
            }
            .onChange(of: draft.text) { _, _ in draft.edited() }
            .onChange(of: focused) { _, isFocused in
                if !isFocused { finishTyping() }
                model.noteNamingFocus(.package, focused: isFocused)
            }
            .onDisappear {
                finishTyping()
                model.noteNamingFocus(.package, focused: false)
            }
        }
    }

    /// What the field holds: the stored name as typed, else the name given.
    private var fieldText: String { model.packageNameFieldText ?? "" }

    private func start(_ name: String) {
        // Written as typed after a pause — nothing trimmed while typing —
        // and trimmed when the typing ends (`finishTyping`).
        draft.start(title: name, compositionID: NamingTarget.packageDraftID,
                    registry: model.pendingEdits) { [model] _, typed in
            model.setPackageName(typed, final: false)
        }
    }

    private func finishTyping() {
        draft.flush()
        model.finishPackageName()
    }

    private func status(of resolution: DCPPackageName.Resolution) -> String {
        switch resolution.origin {
        case .followsCPL:
            if let only = project.compositions.first, DCPPackageName.isUnnamedCPLTitle(only.title) {
                return String(localized: "Follows the CPL's name — the CPL is not named yet")
            }
            return String(localized: "Follows the CPL's name")
        case .explicit: return String(localized: "The package's own name")
        case .combined: return String(localized: "Several CPLs — the naming helper's name")
        }
    }

    private func statusHelp(of resolution: DCPPackageName.Resolution) -> String {
        switch resolution.origin {
        case .followsCPL:
            return String(localized: "A package of one CPL is named after it, as the export writes the CPL's name, and follows it when the CPL is renamed.")
        case .explicit:
            return String(localized: "Set here or by the naming helper. Renaming a CPL does not change it.")
        case .combined:
            return String(localized: "A package of several CPLs needs a name of its own. Until one is typed here, the naming helper's name is used.")
        }
    }
}
