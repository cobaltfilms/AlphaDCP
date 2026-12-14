import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AlphaSubDCPWrite
import AlphaDCPKit

// MARK: - Where the address book lives, and what keeps it safe
//
// Three things that only matter once a facility has more than one station, or
// more than one bad day: the shared folder that keeps several stations' key
// libraries the same, the backups that keep it recoverable, and the signer
// every station needs in common for a shared DKDM to open anywhere.
//
// The sheet holds no copy of any of it. Settings are read from and written to
// the sync controller, which owns them; the signer is read from the model,
// which re-reads it when it changes.

// MARK: The line under the sidebar

struct KeyLibraryStatusBar: View {
    @ObservedObject var sync: KeyLibrarySyncController
    let openLibrary: () -> Void

    var body: some View {
        let shown = KeyLibrarySyncController.Presentation(sync.status, folder: sync.sharedFolder)
        HStack(spacing: 6) {
            Image(systemName: shown.symbol).foregroundStyle(shown.tint)
            Text(verbatim: shown.text)
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
                .help(shown.text)
            Spacer(minLength: 4)
            Button(String(localized: "Library…"), action: openLibrary)
                .controlSize(.small)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }
}

extension KeyLibrarySyncController {
    /// A status as one line of text with an icon. Kept apart from the views
    /// so the wording is the same in the status bar and the sheet.
    struct Presentation: Equatable {
        var symbol: String
        var text: String
        var tint: Color

        init(_ status: Status, folder: URL?) {
            let path = folder.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? ""
            switch status {
            case .off:
                symbol = "internaldrive"
                text = String(localized: "Kept on this station only")
                tint = .secondary
            case .idle:
                symbol = "externaldrive.connected.to.line.below"
                text = String(localized: "Shared through \(path)")
                tint = .secondary
            case .syncing:
                symbol = "arrow.triangle.2.circlepath"
                text = String(localized: "Syncing with \(path)…")
                tint = .accentColor
            case .synced(let date, _):
                let time = date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated,
                                          time: .shortened)
                symbol = "checkmark.circle"
                text = String(localized: "Synced \(time) with \(path)")
                tint = .green
            case .unreachable:
                symbol = "exclamationmark.triangle"
                text = String(localized: "Shared folder unreachable — changes kept on this station")
                tint = .orange
            case .failed(let message):
                symbol = "xmark.octagon"
                text = String(localized: "Sync failed: \(message)")
                tint = .red
            }
        }
    }
}

// MARK: The sheet

struct KeyLibrarySheet: View {
    @ObservedObject var keys: KeyManagementModel
    @ObservedObject var sync: KeyLibrarySyncController
    @Environment(\.dismiss) private var dismiss

    @State private var sharingBusy = false
    @State private var sharingMessage: String?
    @State private var sharingError: String?
    @State private var backupBusy = false
    @State private var backupMessage: String?
    @State private var backupError: String?
    @State private var keyFilesFolder: URL? = DCPDigestLibrary.folder
    @State private var keyFilesIndexed: Int?
    @State private var keyFilesBusy = false
    /// Bumped when the signer changes, so the signer section reads it again.
    @State private var signerGeneration = 0

    var body: some View {
        VStack(spacing: 0) {
            Form {
                sharedSection
                backupSection
                keyFilesSection
                signerSection
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button(String(localized: "Done")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 620)
        .frame(minHeight: 560, idealHeight: 760, maxHeight: .infinity)
    }

    private static func display(_ url: URL?) -> String {
        url.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? "—"
    }

    // MARK: Shared folder

    private var sharedSection: some View {
        Section {
            LabeledContent(String(localized: "Shared folder")) {
                Text(verbatim: Self.display(sync.sharedFolder))
                    .lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
            }
            let shown = KeyLibrarySyncController.Presentation(sync.status, folder: sync.sharedFolder)
            Label {
                Text(verbatim: shown.text).font(.callout)
            } icon: {
                Image(systemName: shown.symbol).foregroundStyle(shown.tint)
            }
            if case .synced(_, let report) = sync.status, report != KeyLibrarySync.SyncReport() {
                let pulledText = "\(report.pulled)"
                let pushedText = "\(report.pushed)"
                Text("Last pass: \(pulledText) received, \(pushedText) sent.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            let conflicts = KeyLibraryFiles.keptConflicts(in: keys.store.root).count
            if conflicts > 0 {
                let countText = "\(conflicts)"
                HStack(alignment: .firstTextBaseline) {
                    Label {
                        Text("\(countText) version(s) edited at the same time as another station's were kept aside. The newer version is in use; a site keeps the screens of both.")
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "doc.on.doc").foregroundStyle(.orange)
                    }
                    .font(.caption)
                    Spacer()
                    Button(String(localized: "Show in Finder")) {
                        NSWorkspace.shared.activateFileViewerSelecting(KeyLibraryFiles.keptConflicts(in: keys.store.root))
                    }
                    .controlSize(.small)
                }
            }
            Text("Choose a folder on a server share, or one kept by a cloud client such as Nextcloud, Dropbox or Google Drive. Every station that chooses the same folder shares the same address book, DKDMs and history. Each station keeps its own full copy and goes on working when the folder can't be reached.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(sync.isEnabled ? String(localized: "Change Folder…") : String(localized: "Choose Folder…")) {
                    chooseSharedFolder()
                }
                Button(String(localized: "Sync Now")) {
                    Task { await sync.syncNow() }
                }
                .disabled(!sync.isEnabled || sync.status == .syncing)
                Spacer()
                if sharingBusy { ProgressView().controlSize(.small) }
                Button(String(localized: "Stop Sharing")) {
                    sync.stopSharing()
                    sharingMessage = String(localized: "This station keeps its library. The shared folder keeps its copy for the other stations.")
                    sharingError = nil
                }
                .disabled(!sync.isEnabled)
            }
            .disabled(sharingBusy)
            if let sharingMessage {
                Text(verbatim: sharingMessage).font(.caption).foregroundStyle(.secondary)
            }
            if let sharingError {
                Label(sharingError, systemImage: "xmark.octagon.fill")
                    .font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
        } header: {
            Text("Shared library").font(.headline)
        }
    }

    private func chooseSharedFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Share Here")
        panel.message = String(localized: "Choose an empty folder to start a shared library, or the folder another station already shares.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        sharingBusy = true
        sharingMessage = nil
        sharingError = nil
        Task { @MainActor in
            do {
                let report = try await sync.shareLibrary(in: url)
                let pulledText = "\(report.pulled)"
                let pushedText = "\(report.pushed)"
                sharingMessage = String(localized: "Library shared: \(pushedText) record(s) sent, \(pulledText) received.")
            } catch {
                sharingError = error.localizedDescription
            }
            sharingBusy = false
        }
    }

    // MARK: Key files

    /// The facility's folder of .dcpdig files, searched for the keys of any
    /// encrypted DCP (`DCPDigestLibrary`).
    private var keyFilesSection: some View {
        Section {
            LabeledContent(String(localized: "Key files folder")) {
                HStack {
                    Text(verbatim: Self.display(keyFilesFolder))
                        .lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                    Button(String(localized: "Choose…")) { chooseKeyFilesFolder() }
                }
            }
            Text("Searched, with its subfolders, for the keys of an encrypted DCP — when it is opened, checked or issued for — after the files beside the package and the keystore. The .dcpdig and .keys.json files are read in place; a key file that opens a DCP is kept in the keystore.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(String(localized: "Index Now")) { indexKeyFiles() }
                    .disabled(keyFilesFolder == nil || keyFilesBusy)
                if keyFilesBusy { ProgressView().controlSize(.small) }
                if let count = keyFilesIndexed {
                    Text(count == 1 ? String(localized: "1 key file found")
                                    : String(localized: "\(String(count)) key files found"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
        } header: {
            Text("Key files").font(.headline)
        }
    }

    private func chooseKeyFilesFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose the folder where the facility keeps its .dcpdig files — a folder per film is fine.")
        panel.directoryURL = keyFilesFolder
        guard panel.runModal() == .OK, let url = panel.url else { return }
        DCPDigestLibrary.folder = url
        keyFilesFolder = url
        indexKeyFiles()
    }

    private func indexKeyFiles() {
        guard let folder = keyFilesFolder else { return }
        keyFilesBusy = true
        Task.detached {
            let count = DCPDigestLibrary.index(of: folder).count
            await MainActor.run {
                keyFilesIndexed = count
                keyFilesBusy = false
            }
        }
    }

    // MARK: Backups

    private var backupSection: some View {
        Section {
            LabeledContent(String(localized: "Backup folder")) {
                HStack {
                    Text(verbatim: Self.display(sync.backupFolder))
                        .lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                    Button(String(localized: "Choose…")) { chooseBackupFolder() }
                }
            }
            Picker(String(localized: "Back up"), selection: Binding(
                get: { sync.backupFrequency }, set: { sync.backupFrequency = $0 })) {
                Text("Never").tag(KeyLibrarySyncController.BackupFrequency.off)
                Text("Every day").tag(KeyLibrarySyncController.BackupFrequency.daily)
                Text("Every week").tag(KeyLibrarySyncController.BackupFrequency.weekly)
            }
            .disabled(sync.backupFolder == nil)
            let keepText = "\(sync.backupKeep)"
            Stepper(value: Binding(get: { sync.backupKeep }, set: { sync.backupKeep = $0 }), in: 1...365) {
                Text("Keep the last \(keepText) backups of this station")
            }
            LabeledContent(String(localized: "Last backup")) {
                Text(verbatim: sync.lastBackup.map { $0.formatted(date: .abbreviated, time: .shortened) }
                     ?? String(localized: "None yet"))
            }
            Text("A backup is a zip of this station's library: the address book, the DKDMs and the history. It never holds a private key. Restoring merges a backup into the library — what it holds comes back, and nothing is removed.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(String(localized: "Back Up Now")) { backUpNow() }
                    .disabled(sync.backupFolder == nil)
                Button(String(localized: "Restore from Backup…")) { restore() }
                Spacer()
                if backupBusy { ProgressView().controlSize(.small) }
            }
            .disabled(backupBusy)
            if let backupMessage {
                Text(verbatim: backupMessage).font(.caption).foregroundStyle(.secondary)
            }
            if let backupError {
                Label(backupError, systemImage: "xmark.octagon.fill")
                    .font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
        } header: {
            Text("Backups").font(.headline)
        }
    }

    private func chooseBackupFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose where backups are written — a cloud folder or a server share keeps them off this Mac.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        sync.backupFolder = url
        if sync.backupFrequency == .off { sync.backupFrequency = .daily }
    }

    private func backUpNow() {
        backupBusy = true
        backupMessage = nil
        backupError = nil
        Task { @MainActor in
            do {
                let url = try await sync.backUpNow()
                let name = url.lastPathComponent
                backupMessage = String(localized: "Backed up to \(name).")
            } catch {
                backupError = error.localizedDescription
            }
            backupBusy = false
        }
    }

    private func restore() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.zip]
        panel.directoryURL = sync.backupFolder
        panel.prompt = String(localized: "Restore")
        panel.message = String(localized: "Choose a Key Management backup. What it holds is merged into the library; nothing is removed.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        backupBusy = true
        backupMessage = nil
        backupError = nil
        Task { @MainActor in
            do {
                let report = try await sync.restore(from: url)
                let countText = "\(report.pulled)"
                backupMessage = String(localized: "\(countText) record(s) restored.")
            } catch {
                backupError = error.localizedDescription
            }
            backupBusy = false
        }
    }

    // MARK: Signer

    private var signerSection: some View {
        Section {
            let _ = signerGeneration
            LabeledContent(String(localized: "This station signs as")) {
                Text(verbatim: keys.stationSigner?.commonName ?? "—")
                    .lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
            }
            // Said from what is in the library, not from how the signer was
            // installed: the station whose self-signed signer the others
            // imported holds the right one, and telling it otherwise would
            // push the operator to replace the signer every station uses.
            if sync.isEnabled, keys.dkdmsForAnotherSigner > 0 {
                let countText = "\(keys.dkdmsForAnotherSigner)"
                Label {
                    Text("\(countText) DKDM(s) in this library are addressed to another signer and can't be opened on this station. Use the same signer on every station: export it from one station and import it on the others.")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .font(.callout)
            }
            SignerTransferControls {
                keys.refreshStationSigner()
                signerGeneration += 1
            }
        } header: {
            Text("Signer").font(.headline)
        }
    }
}
