import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubUI
import AlphaDCPKit

// MARK: - Keys: what this installation can issue from
//
// Three things, in the order they are needed:
//
//   * this installation's certificate — what a distributor addresses a DKDM
//     to. Sending it is how a DKDM arrives in the first place;
//   * the DKDMs received — each one a licence to issue KDMs for one
//     composition, for a period;
//   * the content keys of the packages this Mac encrypted itself.

struct KeyLibraryView: View {
    @ObservedObject var keys: KeyManagementModel
    @ObservedObject var store: KeyLibraryStore

    init(keys: KeyManagementModel) {
        self.keys = keys
        self.store = keys.store
    }

    @State private var digests: [KeyManagementModel.KeySourceItem] = []
    @State private var digestRefresh: Task<Void, Never>?
    @State private var identity: DCPSigner.Identity?
    @State private var leafInfo: CertificateInfo?
    @State private var message: String?
    @State private var messageIsError = false
    @State private var showingKeyStore = false
    @State private var pendingRemoval: ReceivedDKDM?

    var body: some View {
        Form {
            installationSection
            dkdmSection
            digestSection
            if let message {
                Text(verbatim: message)
                    .font(.caption)
                    .foregroundStyle(messageIsError ? Color.red : Color.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: reload)
        .onChange(of: store.library.receivedDKDMs) { _, _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: .dcpSignerDidChange)) { _ in reload() }
        .sheet(isPresented: $showingKeyStore, onDismiss: reload) {
            ContentKeyStoreSheet()
        }
        .alert(String(localized: "Remove this DKDM?"),
               isPresented: Binding(get: { pendingRemoval != nil },
                                    set: { if !$0 { pendingRemoval = nil } }),
               presenting: pendingRemoval) { dkdm in
            Button(String(localized: "Remove"), role: .destructive) {
                try? store.removeReceivedDKDM(id: dkdm.id)
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: { dkdm in
            Text(verbatim: removalMessage(dkdm))
        }
    }

    /// What removing a DKDM really does, which depends on where it was
    /// received and on whether the library is shared. A DKDM addressed to
    /// another signer was received at the station that holds that signer;
    /// removing it here removes it there too, and that station may be the
    /// only one issuing from it.
    private func removalMessage(_ dkdm: ReceivedDKDM) -> String {
        if keys.recipientMatch(dkdm) == .anotherSigner {
            return String(localized: "This DKDM is addressed to another station's signer, and its keys were never stored on this Mac. Removing it takes it off every station that shares this library, including the one that can open it.")
        }
        if keys.sync.isEnabled {
            return String(localized: "The DKDM leaves the library on every station that shares it, including the station it was received at. Its keys stay in the content-key store of the Mac that received it, so the package still opens there.")
        }
        return String(localized: "The DKDM file leaves the library. Its keys stay in this Mac's content-key store, so the package still opens here.")
    }

    // MARK: This installation

    private var installationSection: some View {
        Section {
            LabeledContent(String(localized: "Certificate")) {
                Text(verbatim: identity?.commonName ?? "—").textSelection(.enabled)
            }
            if let leafInfo {
                LabeledContent(String(localized: "dnQualifier")) {
                    Text(verbatim: leafInfo.dnQualifier ?? "—")
                        .font(.caption.monospaced()).textSelection(.enabled)
                }
                LabeledContent(String(localized: "Thumbprint")) {
                    Text(verbatim: leafInfo.thumbprint)
                        .font(.caption.monospaced()).textSelection(.enabled)
                }
                LabeledContent(String(localized: "Valid until")) {
                    let (text, colour) = KeyManagementModel.expiryText(leafInfo)
                    Text(verbatim: text).foregroundStyle(colour)
                }
            }
            HStack {
                Text("Send this certificate to a distributor or lab so they can address DKDMs to AlphaDCP. Only the public certificate is written; the private key never leaves this Mac.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(String(localized: "Export Certificate…")) { exportCertificate() }
            }
        } header: {
            Text("This installation").font(.headline)
        }
    }

    // MARK: Received DKDMs

    private var dkdmSection: some View {
        Section {
            if store.library.receivedDKDMs.isEmpty {
                Text("No DKDM received yet. When a distributor sends one addressed to this installation, import it here and issue the cinema KDMs from it.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(store.library.receivedDKDMs.sorted { $0.received > $1.received }) { dkdm in
                    dkdmRow(dkdm)
                }
            }
            HStack {
                Spacer()
                Button(String(localized: "Import DKDM…")) { importDKDM() }
            }
        } header: {
            Text("Received DKDMs").font(.headline)
        }
    }

    private func dkdmRow(_ dkdm: ReceivedDKDM) -> some View {
        let now = Date()
        // With a shared library, DKDMs received at other stations are listed
        // here too. One addressed to a different signer cannot be opened on
        // this station: it stays visible, dimmed, so nobody wonders where it
        // went, but it is not offered as something to issue from.
        let foreign = keys.recipientMatch(dkdm) == .anotherSigner
        let status: (String, Color) = foreign
            ? (String(localized: "Addressed to another signer"), .orange)
            : now < dkdm.notBefore ? (String(localized: "not yet valid"), .orange)
            : now >= dkdm.notAfter ? (String(localized: "expired"), .red)
            : (String(localized: "valid"), .green)
        return HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: dkdm.contentTitle).font(.callout.weight(.medium))
                let keyText = "\(dkdm.keyCount)"
                Text(verbatim: KeyManagementModel.windowText(dkdm.notBefore, dkdm.notAfter)
                     + " · " + String(localized: "\(keyText) key(s)") + " · " + dkdm.originalFilename)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            .opacity(foreign ? 0.45 : 1)
            Spacer()
            Text(verbatim: status.0).font(.caption).foregroundStyle(status.1)
                .help(foreign ? String(localized: "Addressed to \(dkdm.recipientSubject). Import that signer on this station to open it.") : "")
            Button(String(localized: "Issue KDMs…")) {
                keys.issue(.init(source: .dkdm(dkdm.id), kind: .kdm))
            }
            .disabled(foreign || !dkdm.isUsable())
            Menu {
                Button(String(localized: "Show in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([store.fileURL(for: dkdm)])
                }
                Button(String(localized: "Remove…")) { pendingRemoval = dkdm }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    // MARK: Keys on this Mac

    private var digestSection: some View {
        Section {
            if digests.isEmpty {
                Text("No content keys on this Mac. An encrypted export writes them here as well as beside the package.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(digests) { item in
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: item.title).font(.callout.weight(.medium))
                            Text(verbatim: item.detail).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        Button(String(localized: "Issue KDMs…")) {
                            keys.issue(.init(source: item.ref, kind: .kdm))
                        }
                        Button(String(localized: "Issue DKDMs…")) {
                            keys.issue(.init(source: item.ref, kind: .dkdm))
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button(String(localized: "Content Key Store…")) { showingKeyStore = true }
            }
        } header: {
            Text("Keys on this Mac").font(.headline)
        }
    }

    // MARK: Actions

    private func reload() {
        // `DCPSigner.shared()` creates the signer on a station that has none
        // and renews one near its end; either changes which DKDMs open here,
        // so the model reads the signer again after it, and the digests —
        // which hide behind the DKDMs that open — are listed last.
        leafInfo = (try? DCPSigner.shared()).flatMap { CertificateInfo.read($0.leafCert) }
        identity = DCPSigner.currentIdentity()
        keys.refreshStationSigner()
        digests = keys.storedDigests()
        // The key files folder after, off the main actor (a cloud drive
        // can take minutes to read).
        digestRefresh?.cancel()
        digestRefresh = Task {
            let all = await keys.storedDigestsWithKeyFilesFolder()
            guard !Task.isCancelled else { return }
            digests = all
        }
    }

    private func say(_ text: String, error: Bool = false) {
        message = text
        messageIsError = error
    }

    private func importDKDM() {
        let panel = NSOpenPanel()
        panel.message = String(localized: "Choose DKDMs (.xml or .kdm) addressed to this installation's certificate.")
        panel.prompt = String(localized: "Import")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        var types: [UTType] = [.xml]
        if let kdm = UTType(filenameExtension: "kdm") { types.append(kdm) }
        panel.allowedContentTypes = types
        guard panel.runModal() == .OK else { return }
        var imported = 0
        var failures: [String] = []
        for url in panel.urls {
            do {
                try keys.importDKDM(at: url)
                imported += 1
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        if failures.isEmpty {
            let countText = "\(imported)"
            say(String(localized: "\(countText) DKDM(s) imported."))
        } else {
            say(failures.joined(separator: "\n"), error: true)
        }
    }

    private func exportCertificate() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Export Here")
        panel.message = String(localized: "Choose a folder to write the signer certificate (.pem and .crt)")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let written = try DCPSigner.shared().exportLeafCertificate(toDirectory: url, baseName: "AlphaDCP-certificate")
            NSWorkspace.shared.activateFileViewerSelecting(written)
            say(String(localized: "Certificate exported."))
        } catch {
            say(error.localizedDescription, error: true)
        }
    }
}
