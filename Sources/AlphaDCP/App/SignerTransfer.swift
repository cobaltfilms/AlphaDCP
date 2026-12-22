import Foundation
import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AlphaSubDCPWrite
import AlphaDCPKit

// MARK: - Using one signer on every station
//
// The signer belongs to the facility running the app — a self-signed chain
// made here under its own name, or one bought from a registered CA — and the
// facility decides which stations sign as it. With a shared key library that
// is every station: a DKDM is encrypted to one leaf, and a station holding a
// different one can list the DKDM but never open it.
//
// So the signer can be exported from the station that has it and imported on
// the others, sealed in a passphrase-protected `.alphadcpsigner` file (see
// `SignerPackage`). Three things are guarded on top of the crypto:
//
// - The file is never written into the key library, its shared folder or the
//   backup folder. Those are copied to other machines and services as a
//   matter of course; the signer travels only where the operator carries it.
// - An import replaces the installed signer only once it has proven itself.
//   `DCPSigner.importChain` clears the store before it test-signs, so the
//   current store is moved aside first and put back if the import fails: a
//   bad file, or a wrong passphrase, changes nothing. The signer sheet's own
//   import and regenerate buttons go through the same set-aside (`replacing`).
// - The signer an import replaced is never deleted. Every DKDM ever addressed
//   to it opens only with its private key, and an import on the wrong station
//   — the one holding the facility's CA-bought signer — or of the wrong file
//   would otherwise lose that key for good. It stays beside the store, owner-
//   only, and the same two buttons offer to put it back.
//
// The flows live here rather than in a view, so the signer sheet and the Key
// Management library sheet offer the same two actions with the same checks.

struct SignerTransfer: Sendable {

    /// The folder `install` writes the signer into. Moved aside during an
    /// import so a failed one can be undone.
    var signerDirectory: URL
    /// Makes sure a signer exists before it is exported (the first signed
    /// export would otherwise be what creates it).
    var prepareSigner: @Sendable () throws -> Void
    /// Installs the decrypted PEM files as this station's signer.
    var installChain: @Sendable ([URL]) throws -> Void
    /// Where the decrypted PEMs live for the few milliseconds of an install.
    var temporaryParent: URL
    /// Called after the installed signer changed — an import, a restore, a
    /// regeneration — to bring what is kept beside it into line.
    var signerDidChange: @Sendable () -> Void = {}

    /// The real signer store.
    static let live = SignerTransfer(
        signerDirectory: DCPSigner.storeDirectory,
        prepareSigner: { _ = try DCPSigner.shared() },
        installChain: { urls in
            if urls.contains(where: { $0.lastPathComponent == "root.key" }) {
                try installSelfGenerated(urls, into: DCPSigner.storeDirectory)
            } else {
                try DCPSigner.importChain(from: urls)
            }
            adoptOrganization()
        },
        temporaryParent: FileManager.default.temporaryDirectory,
        signerDidChange: { adoptOrganization() })

    /// The organization of the installed leaf becomes the one `DCPSigner`
    /// reissues a self-signed chain under, and the one the signer sheet
    /// offers. Left as it was, a station that imported another facility's
    /// signer and then restored its own would reissue its own chain, at the
    /// next renewal, under the other facility's name.
    static func adoptOrganization() {
        let leaf = DCPSigner.storeDirectory.appendingPathComponent("leaf.pem")
        if let org = CertificateInfo.read(leaf)?.organization, !org.isEmpty {
            DCPSigner.organization = org
        }
    }

    /// A chain the app generated, carried with its CA keys (see
    /// `SignerPackage.Contents`): written into the store as it was on the
    /// other station, without the `.imported` marker, so `DCPSigner` renews
    /// it here as it does there — around the same keys, under the same
    /// organization. Then it must sign, or the install fails and is undone.
    static func installSelfGenerated(_ urls: [URL], into store: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: store, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        for url in urls {
            let target = store.appendingPathComponent(url.lastPathComponent)
            try? fm.removeItem(at: target)
            try fm.copyItem(at: url, to: target)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        }
        // Before the first `shared()`, which reissues the chain if this
        // build's format is newer — under this name, not the default.
        adoptOrganization()
        try DCPSigner.shared().verifyCanSign()
    }

    static let fileType = UTType(filenameExtension: SignerPackage.fileExtension) ?? .data

    enum TransferError: LocalizedError, Equatable {
        case passphrasesDiffer
        case forbiddenDestination

        var errorDescription: String? {
            switch self {
            case .passphrasesDiffer:
                return String(localized: "The two passphrases are not the same.")
            case .forbiddenDestination:
                return String(localized: "The signer file can't be saved in the key library, its shared folder or the backup folder: those are copied to other computers. Choose another place, such as a USB stick.")
            }
        }
    }

    // MARK: Without UI

    /// Seals the installed signer into `file`. The passphrase is checked
    /// before any slow work, so a typo is reported at once.
    @discardableResult
    func export(passphrase: String, confirmation: String, to file: URL,
                excluding folders: [URL]) throws -> URL {
        try SignerPackage.checkPassphrase(passphrase)
        guard passphrase == confirmation else { throw TransferError.passphrasesDiffer }
        guard SignerPackage.isAllowedDestination(file, excluding: folders + [signerDirectory]) else {
            throw TransferError.forbiddenDestination
        }
        try prepareSigner()
        let contents = try SignerPackage.Contents.read(fromSignerDirectory: signerDirectory)
        let package = try SignerPackage.seal(contents, passphrase: passphrase)
        try package.encoded().write(to: file, options: [.atomic])
        // Encrypted already; owner-only all the same, since nobody else on
        // this Mac has any business copying it.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return file
    }

    /// Opens a signer file. Nothing is installed: a wrong passphrase fails
    /// here, before the current signer is touched.
    func open(_ file: URL, passphrase: String) throws -> SignerPackage.Contents {
        let data = try Data(contentsOf: file)
        return try SignerPackage.decode(data).open(passphrase: passphrase)
    }

    /// Installs `contents` as this station's signer, or leaves the current
    /// one exactly as it was. The signer it replaces is kept (see
    /// `replacedSigners`).
    func install(_ contents: SignerPackage.Contents, at date: Date = Date()) throws {
        try replacing(at: date) {
            try contents.withTemporaryFiles(under: temporaryParent) { try installChain($0) }
        }
    }

    /// Runs `body`, which writes a new signer into the store, with the
    /// current one moved aside first: kept if `body` succeeds (see
    /// `replacedSigners`), put back exactly as it was if it throws.
    ///
    /// Every path that replaces the signer goes through here — this
    /// station's own "Import Signing Certificate…" and "Regenerate" as much
    /// as an import from another station. `DCPSigner.importChain` and
    /// `regenerate` both start by deleting the store; called directly, a
    /// wrong set of PEMs or one click on Regenerate on the station holding
    /// the facility's CA-bought signer would lose its key for good.
    func replacing(at date: Date = Date(), _ body: () throws -> Void) throws {
        let fm = FileManager.default
        let store = signerDirectory
        let aside = replacedLocation(at: date)
        let hadStore = fm.fileExists(atPath: store.path)
        if hadStore { try fm.moveItem(at: store, to: aside) }
        do {
            try body()
        } catch {
            // Whatever the failed install left in the store goes: on a
            // station that had no signer, a facility key left there without
            // its markers would have the next `DCPSigner.shared()` build a
            // self-signed chain around it.
            try? fm.removeItem(at: store)
            if hadStore { try? fm.moveItem(at: aside, to: store) }
            throw error
        }
        if hadStore { Self.makeOwnerOnly(aside) }
        signerDidChange()
    }

    // MARK: Signers replaced here

    /// A signer an import replaced, kept beside the store.
    struct ReplacedSigner: Identifiable, Equatable, Sendable {
        var folder: URL
        var replaced: Date
        var commonName: String?
        var organization: String?
        var id: URL { folder }
    }

    private var replacedPrefix: String { ".\(signerDirectory.lastPathComponent)-replaced-" }

    private static let replacedStampFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()

    private func replacedLocation(at date: Date) -> URL {
        let parent = signerDirectory.deletingLastPathComponent()
        var url = parent.appendingPathComponent(replacedPrefix + Self.replacedStampFormat.string(from: date),
                                                isDirectory: true)
        if FileManager.default.fileExists(atPath: url.path) {
            url = parent.appendingPathComponent(url.lastPathComponent + "-" + UUID().uuidString.prefix(8),
                                                isDirectory: true)
        }
        return url
    }

    private static func makeOwnerOnly(_ folder: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    }

    /// Every signer an import or a restore replaced on this station, the
    /// most recent first.
    func replacedSigners() -> [ReplacedSigner] {
        let parent = signerDirectory.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        return names.filter { $0.hasPrefix(replacedPrefix) }.compactMap { name -> ReplacedSigner? in
            let folder = parent.appendingPathComponent(name, isDirectory: true)
            let leaf = folder.appendingPathComponent("leaf.pem")
            guard FileManager.default.fileExists(atPath: leaf.path) else { return nil }
            let stamp = String(name.dropFirst(replacedPrefix.count).prefix(15))
            let info = CertificateInfo.read(leaf)
            return ReplacedSigner(folder: folder,
                                  replaced: Self.replacedStampFormat.date(from: stamp) ?? .distantPast,
                                  commonName: info?.commonName, organization: info?.organization)
        }
        .sorted { $0.replaced > $1.replaced }
    }

    /// Puts a replaced signer back. The one installed now is kept in turn,
    /// so a restore can be undone the same way.
    func restore(_ replaced: ReplacedSigner, at date: Date = Date()) throws {
        let fm = FileManager.default
        let store = signerDirectory
        let aside = replacedLocation(at: date)
        let hadStore = fm.fileExists(atPath: store.path)
        if hadStore { try fm.moveItem(at: store, to: aside) }
        do {
            try fm.moveItem(at: replaced.folder, to: store)
        } catch {
            if hadStore { try? fm.moveItem(at: aside, to: store) }
            throw error
        }
        if hadStore { Self.makeOwnerOnly(aside) }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: store.path)
        signerDidChange()
    }

    // MARK: With UI

    /// The folders a signer file must stay out of.
    @MainActor
    static func foldersCopiedElsewhere() -> [URL] {
        let sync = KeyLibrarySyncController.shared
        return [KeyLibraryStore.shared.root, sync.sharedFolder, sync.backupFolder].compactMap { $0 }
    }

    /// Save panel, passphrase twice, then the export off the main actor.
    /// Nil when the operator cancelled.
    @MainActor
    func exportInteractively() async throws -> URL? {
        try await Task.detached(priority: .userInitiated) { [self] in try prepareSigner() }.value
        let organization = (try? SignerPackage.Contents.read(fromSignerDirectory: signerDirectory))?
            .leafInfo?.organization
        let panel = NSSavePanel()
        panel.title = String(localized: "Export Signer for Another Station")
        panel.message = String(localized: "Whoever has this file and its passphrase can sign DCPs and open DKDMs as your facility. Save it on a USB stick or another private place, never in a shared or synced folder.")
        panel.nameFieldStringValue = SignerPackage.suggestedFileName(organization: organization)
        panel.allowedContentTypes = [Self.fileType]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let file = panel.url else { return nil }
        let excluded = Self.foldersCopiedElsewhere()
        guard SignerPackage.isAllowedDestination(file, excluding: excluded + [signerDirectory]) else {
            throw TransferError.forbiddenDestination
        }

        var problem: String?
        while true {
            guard let entered = Self.askPassphrase(confirm: true, problem: problem) else { return nil }
            let (passphrase, confirmation) = entered
            do {
                try SignerPackage.checkPassphrase(passphrase)
                guard passphrase == confirmation else { throw TransferError.passphrasesDiffer }
            } catch {
                problem = error.localizedDescription
                continue
            }
            return try await Task.detached(priority: .userInitiated) { [self] in
                try export(passphrase: passphrase, confirmation: confirmation, to: file, excluding: excluded)
            }.value
        }
    }

    /// Open panel, passphrase (asked again while it is wrong), a last
    /// confirmation naming the signer, then the install. Returns the new
    /// leaf's CommonName, or nil when the operator cancelled.
    @MainActor
    func importInteractively() async throws -> String? {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Import Signer from Another Station")
        panel.message = String(localized: "Choose the .alphadcpsigner file exported on the other station.")
        panel.allowedContentTypes = [Self.fileType]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let file = panel.url else { return nil }
        // A file that is not a signer at all should not cost a passphrase.
        _ = try SignerPackage.decode(Data(contentsOf: file))

        var problem: String?
        var contents: SignerPackage.Contents?
        while contents == nil {
            guard let passphrase = Self.askPassphrase(confirm: false, problem: problem)?.0 else { return nil }
            do {
                contents = try await Task.detached(priority: .userInitiated) { [self] in
                    try open(file, passphrase: passphrase)
                }.value
            } catch SignerPackage.PackageError.wrongPassphraseOrDamaged {
                problem = SignerPackage.PackageError.wrongPassphraseOrDamaged.errorDescription
            }
        }
        guard let contents else { return nil }
        let name = contents.leafInfo?.commonName ?? "—"
        guard Self.confirmReplace(with: name, organization: contents.leafInfo?.organization) else { return nil }
        try await Task.detached(priority: .userInitiated) { [self] in try install(contents) }.value
        NotificationCenter.default.post(name: .dcpSignerDidChange, object: nil)
        return name
    }

    // MARK: Dialogs

    /// A modal alert with one or two secure fields. Nil on Cancel.
    @MainActor
    private static func askPassphrase(confirm: Bool, problem: String?) -> (String, String)? {
        let alert = NSAlert()
        alert.alertStyle = confirm ? .warning : .informational
        alert.messageText = confirm
            ? String(localized: "Protect the signer with a passphrase")
            : String(localized: "Enter the signer's passphrase")
        let minimumText = "\(SignerPackage.minimumPassphraseLength)"
        var info = confirm
            ? String(localized: "Whoever has this file and its passphrase can sign DCPs and open DKDMs as your facility. Use at least \(minimumText) characters, and give the passphrase to the other station separately from the file.")
            : String(localized: "The passphrase chosen when the signer was exported.")
        if let problem { info = problem + "\n\n" + info }
        alert.informativeText = info
        alert.addButton(withTitle: confirm ? String(localized: "Export") : String(localized: "Import"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        let first = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        first.placeholderString = String(localized: "Passphrase")
        let second = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        second.placeholderString = String(localized: "Passphrase again")
        // A stack view sizes its fields by constraint, not by their frames:
        // without a width each field collapsed to zero on macOS 27, the alert
        // showed no field at all, and Export looped on "too short" for the
        // empty passphrase it could only ever send.
        for field in [first, second] {
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: 300).isActive = true
        }
        let stack = NSStackView(views: confirm ? [first, second] : [first])
        stack.orientation = .vertical
        stack.spacing = 8
        stack.setFrameSize(NSSize(width: 300, height: stack.fittingSize.height))
        alert.accessoryView = stack
        alert.window.initialFirstResponder = first

        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return (first.stringValue, confirm ? second.stringValue : first.stringValue)
    }

    /// Asks before a replaced signer is put back, then puts it back. Returns
    /// its CommonName, or nil when the operator cancelled.
    @MainActor
    func restoreInteractively(_ replaced: ReplacedSigner) async throws -> String? {
        let name = replaced.commonName ?? "—"
        let alert = NSAlert()
        alert.alertStyle = .warning
        let nameText = replaced.organization.map { "\(name) (\($0))" } ?? name
        alert.messageText = String(localized: "Restore “\(nameText)” as this station's signer?")
        alert.informativeText = String(localized: "The signer installed now is kept too, and can be restored the same way.")
        alert.addButton(withTitle: String(localized: "Restore Signer"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        try await Task.detached(priority: .userInitiated) { [self] in try restore(replaced) }.value
        NotificationCenter.default.post(name: .dcpSignerDidChange, object: nil)
        return name
    }

    @MainActor
    private static func confirmReplace(with commonName: String, organization: String?) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        let nameText = organization.map { "\(commonName) (\($0))" } ?? commonName
        alert.messageText = String(localized: "Use “\(nameText)” as this station's signer?")
        alert.informativeText = String(localized: "It replaces the signer installed here, which is kept on this Mac and can be put back with “Restore a Replaced Signer”. DCPs already signed are unaffected, but DKDMs addressed only to the current signer won't open on this station until it is restored.")
        alert.addButton(withTitle: String(localized: "Replace Signer"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }
}

extension Notification.Name {
    /// Posted after this station's signer was replaced, so anything holding
    /// its identity (the DKDM recipient check) reads it again.
    static let dcpSignerDidChange = Notification.Name("AlphaDCP.signerDidChange")
}

// MARK: - The two buttons, for any sheet that offers them

struct SignerTransferControls: View {
    var transfer: SignerTransfer = .live
    /// Called after an import replaced the signer.
    var onSignerChanged: () -> Void = {}

    @State private var working = false
    @State private var status: String?
    @State private var errorMessage: String?
    @State private var replaced: [SignerTransfer.ReplacedSigner] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    run { try await transfer.exportInteractively().map {
                        String(localized: "Signer exported to \($0.lastPathComponent).")
                    } }
                } label: {
                    Label(String(localized: "Export Signer for Another Station…"), systemImage: "key.horizontal")
                }
                Button {
                    run {
                        guard let name = try await transfer.importInteractively() else { return nil }
                        onSignerChanged()
                        return String(localized: "Signer “\(name)” installed. Signed exports, KDMs and DKDMs on this station now use it.")
                    }
                } label: {
                    Label(String(localized: "Import Signer from Another Station…"), systemImage: "square.and.arrow.down.on.square")
                }
                if !replaced.isEmpty {
                    Menu {
                        ForEach(replaced) { signer in
                            let nameText = signer.commonName ?? "—"
                            let dateText = signer.replaced.formatted(date: .abbreviated, time: .shortened)
                            Button(String(localized: "\(nameText) — replaced \(dateText)")) {
                                run {
                                    guard let name = try await transfer.restoreInteractively(signer) else { return nil }
                                    onSignerChanged()
                                    return String(localized: "Signer “\(name)” restored.")
                                }
                            }
                        }
                    } label: {
                        Label(String(localized: "Restore a Replaced Signer"), systemImage: "clock.arrow.circlepath")
                    }
                    .fixedSize()
                }
            }
            .disabled(working)
            .onAppear { replaced = transfer.replacedSigners() }
            Text("Use the same signer on every station that shares a key library: DKDMs are encrypted to one signer, and only stations holding it can open them. The file is protected by a passphrase; whoever has both can sign as your facility.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if working { HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Working…").font(.caption) } }
            if let status {
                Label(status, systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "xmark.octagon.fill")
                    .foregroundStyle(.red).font(.caption).textSelection(.enabled)
            }
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> String?) {
        working = true; status = nil; errorMessage = nil
        Task { @MainActor in
            do { status = try await action() }
            catch { errorMessage = error.localizedDescription }
            working = false
            replaced = transfer.replacedSigners()
        }
    }
}
