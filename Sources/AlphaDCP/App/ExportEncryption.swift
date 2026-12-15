import SwiftUI
import AppKit
import AlphaSubDCPWrite
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPNaming
import AlphaDCPKit

// MARK: - Encryption at export: the main window's side
//
// GitHub issue cobaltfilms/AlphaDCP#9: a trained operator could not find
// where a DCP is made encrypted. The only switch was in the export window,
// stored per Mac rather than in the project, and shown only for SMPTE once
// Rewrap MXF had been chosen — on an imported OV, which opens on Copy MXF, it
// did not exist on screen at all.
//
// Now the choice is the project's (`DCPPackagingOptions.encrypt`), made from
// where the operator is looking — the File menu, the right-click menu of every
// asset and CPL — and shown there: an "AES" chip on the assets the export will
// encrypt and on each CPL. The export window binds to the same value.

extension AlphaDCPModel {

    /// The project's choice. One stored value: the export window's toggle,
    /// the File menu item and the context menus all read and write this.
    var encryptsAtExport: Bool {
        get { store?.project.packaging.encrypt ?? false }
        set {
            guard let store, newValue != store.project.packaging.encrypt else { return }
            store.snapshotForUndo()
            store.updatePackaging { $0.encrypt = newValue }
            markDirty()
            // The operator's own tick or untick is an answer to the
            // first-export question: an untick is remembered on this Mac so
            // the question does not come back, a tick forgets it (the choice
            // is then in the project). An undo goes round this setter and
            // records nothing.
            if newValue {
                EncryptionDefaults.current.forgetUnencrypted(store.project.id)
            } else {
                EncryptionDefaults.current.recordUnencrypted(store.project.id)
            }
            // An OV with track files was copied; encrypted, it is rewrapped,
            // and that is a new package identity. Said when the choice is
            // made — a right-click away from the export — not discovered when
            // a VF cut against the old OV stops finding its assets.
            if newValue, naming.packageType != "VF", store.project.canBeVersionFile {
                let text = String(localized: "This DCP will be encrypted at export.")
                    .appendingSentence(DCPExportEncryptionText.newIdentity)
                show(text, duration: 10)
            }
        }
    }

    /// What that choice means for the package the export window will write,
    /// with the OV/VF choice it is currently set to.
    var exportEncryption: DCPExportEncryption {
        guard let project = store?.project else {
            return DCPExportEncryption(requested: false, standard: .smpte,
                                       isVersionFile: false, hasComposition: false)
        }
        return DCPExportEncryption.forExport(project: project,
                                             wantsVersionFile: naming.packageType == "VF")
    }

    /// The assets and sources the export will encrypt, for the badges.
    var exportEncryptedItems: DCPExportEncryption.EncryptedItems {
        guard let project = store?.project else { return .init() }
        return exportEncryption.encryptedItems(in: project)
    }

    /// A project created new on this Mac (New Project, a drop on the
    /// welcome screen) takes the Mac's "encrypt new projects" setting — for
    /// SMPTE only, InterOp cannot be encrypted. Not an edit: it is where the
    /// project starts, and nothing is recorded. Imported packages and opened
    /// projects are never marked; they get the first-export question.
    func applyNewProjectEncryptionDefault() {
        guard let store, EncryptionDefaults.current.encryptNewProjects,
              store.project.standard == .smpte else { return }
        store.updatePackaging { $0.encrypt = true }
    }
}

/// Sentences said in more than one place.
enum DCPExportEncryptionText {
    /// Why a forced rewrap matters: the package an encrypted export writes is
    /// not the copied OV any more.
    static var newIdentity: String {
        String(localized: "Its picture and sound will be rewrapped into new track files with new UUIDs — a new package identity: Version Files made against the unencrypted OV will not reference it.")
    }
}

extension String {
    /// Two translated sentences as one paragraph.
    func appendingSentence(_ next: String) -> String {
        [self, next].joined(separator: "\u{20}")
    }
}

// MARK: - The per-Mac side

/// What this Mac remembers about encryption, in its own defaults and never in
/// a project file.
///
/// Up to 1.6.11 the export window's switch (`dcpEncrypt`) was a per-Mac
/// default; it encrypted a VF or a rewrapped OV (a Copy MXF export stayed
/// clear). It is now the project's choice. On a Mac where it was on:
/// - "Encrypt new projects" starts as the old switch's value, read once, and
///   marks projects created new (SMPTE).
/// - An imported package or an older project is never marked: its first
///   export asks, when something in it can be encrypted.
/// - "Export Unencrypted", or the operator unticking Encrypt, is remembered
///   by project id so the question does not come back. "Encrypt" is not
///   recorded: it lives in the project, and an undo or a Don't Save that
///   takes it away brings the question back.
/// A Mac where the old switch was off sees no question and no change.
///
/// Known and accepted: `DCPProject.id` survives a Finder copy or a Save As,
/// so a copy inherits a recorded "unencrypted".
@MainActor
struct EncryptionDefaults {
    static let legacyKey = "dcpEncrypt"
    static let newProjectsKey = "alphadcp.encryptNewProjects"
    static let unencryptedKey = "alphadcp.projectsExportedUnencrypted"

    /// Swapped by tests for a defaults suite of their own.
    static var current = EncryptionDefaults(defaults: .standard)

    let defaults: UserDefaults

    /// Encrypt projects created on this Mac, and ask about the others. The
    /// first read migrates the old switch; the old key is left as it was.
    var encryptNewProjects: Bool {
        get {
            if defaults.object(forKey: Self.newProjectsKey) == nil {
                defaults.set(defaults.bool(forKey: Self.legacyKey), forKey: Self.newProjectsKey)
            }
            return defaults.bool(forKey: Self.newProjectsKey)
        }
        nonmutating set { defaults.set(newValue, forKey: Self.newProjectsKey) }
    }

    private var unencrypted: [String] {
        defaults.stringArray(forKey: Self.unencryptedKey) ?? []
    }

    /// The operator chose, on this Mac, to export this project unencrypted.
    func isRecordedUnencrypted(_ projectID: UUID) -> Bool {
        unencrypted.contains(projectID.uuidString)
    }

    func recordUnencrypted(_ projectID: UUID) {
        guard !isRecordedUnencrypted(projectID) else { return }
        defaults.set(unencrypted + [projectID.uuidString], forKey: Self.unencryptedKey)
    }

    func forgetUnencrypted(_ projectID: UUID) {
        guard isRecordedUnencrypted(projectID) else { return }
        defaults.set(unencrypted.filter { $0 != projectID.uuidString }, forKey: Self.unencryptedKey)
    }

    /// The export must stop and ask: this Mac encrypts by default, the
    /// project is not marked, nobody chose "unencrypted" for it here, and
    /// encrypting would do something — `couldEncrypt` is the export's
    /// verdict with encryption asked for, so InterOp (refused) and a VF with
    /// nothing to encrypt and no key to carry are never asked about.
    func questionIsDue(projectID: UUID, isMarked: Bool,
                       couldEncrypt: DCPExportEncryption) -> Bool {
        !isMarked && couldEncrypt.isEncrypting && encryptNewProjects
            && !isRecordedUnencrypted(projectID)
    }
}

/// The one-time question for an imported or older project, asked before the
/// export folder is chosen. It says what each answer does for this export.
@MainActor
enum EncryptionQuestion {
    enum Answer { case encrypt, exportUnencrypted, cancel }

    /// What "Encrypt" would change for this export.
    enum Effect: Equatable {
        /// An OV on Copy MXF: its track files would be rewrapped.
        case rewrapFromCopy
        /// An OV already rewrapped or encoded: encrypted on the way.
        case encryptAllEssence
        /// A VF (or subtitle-only OV): its subtitle track files.
        case subtitlesOnly
        /// A VF with nothing of its own over an encrypted OV: its key file.
        case referencedKeysOnly
    }

    static func effect(of couldEncrypt: DCPExportEncryption,
                       copiesSourceMedia: Bool) -> Effect {
        switch couldEncrypt.coverage {
        case .allEssence: return copiesSourceMedia ? .rewrapFromCopy : .encryptAllEssence
        case .subtitlesOnly: return .subtitlesOnly
        case .none: return .referencedKeysOnly
        }
    }

    static func message(for effect: Effect) -> String {
        let intro = String(localized: "Encryption is now chosen per project and saved with it. This Mac encrypts new projects, and this project is not marked to be encrypted.")
        let encrypt: String
        let clear: String
        switch effect {
        case .rewrapFromCopy:
            encrypt = String(localized: "Encrypt: the picture and sound are rewrapped into new track files with new identifiers — Version Files made against the unencrypted OV will not reference it — and a key file is written.")
            clear = String(localized: "Export Unencrypted: the track files are copied as they are.")
        case .encryptAllEssence:
            encrypt = String(localized: "Encrypt: picture, sound and subtitles are encrypted, and a key file is written.")
            clear = String(localized: "Export Unencrypted: the package is written in the clear.")
        case .subtitlesOnly:
            encrypt = String(localized: "Encrypt: its subtitle track files are encrypted, and a key file is written.")
            clear = String(localized: "Export Unencrypted: its subtitle track files are written in the clear.")
        case .referencedKeysOnly:
            encrypt = String(localized: "Encrypt: nothing new is encrypted; the key file for the Original Version's encrypted picture and sound is written for this VF.")
            clear = String(localized: "Export Unencrypted: no key file is written for this VF.")
        }
        let memory = String(localized: "Encrypt is saved in the project. Export Unencrypted is remembered for this project on this Mac.")
        return [intro, encrypt, clear, memory].joined(separator: "\u{0A}\u{0A}")
    }

    /// Applies the answer. False when the export is cancelled.
    static func ask(document: AlphaDCPDocument, effect: Effect) -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "Encrypt this DCP?")
        alert.informativeText = message(for: effect)
        alert.addButton(withTitle: String(localized: "Encrypt This DCP"))
        alert.addButton(withTitle: String(localized: "Export Unencrypted"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.alertStyle = .warning
        let answer: Answer
        switch alert.runModal() {
        case .alertFirstButtonReturn:  answer = .encrypt
        case .alertSecondButtonReturn: answer = .exportUnencrypted
        default:                       answer = .cancel
        }
        return apply(answer, to: document)
    }

    /// The answer's effect, apart from the alert so tests can drive it.
    /// "Encrypt" marks the project and records nothing on this Mac; "Export
    /// Unencrypted" is recorded, so it is not asked again.
    static func apply(_ answer: Answer, to document: AlphaDCPDocument) -> Bool {
        switch answer {
        case .cancel:
            return false
        case .encrypt:
            document.encryptPackage = true
        case .exportUnencrypted:
            EncryptionDefaults.current.recordUnencrypted(document.store.project.id)
        }
        return true
    }
}

/// Attaching the signer, once the export is going ahead.
enum DCPExportSigning {
    struct Refusal: Error, Equatable {
        let message: String
    }

    /// The signer an export needs, or why it cannot go ahead. An encrypted
    /// package without a signature is rejected by servers, so an encrypted
    /// export with no signer is refused; a package that was only asked to be
    /// signed is written unsigned and the writer says so, as before.
    static func resolve<Signer>(needed: Bool, encrypting: Bool,
                                obtain: () throws -> Signer) -> Result<Signer?, Refusal> {
        guard needed else { return .success(nil) }
        do {
            return .success(try obtain())
        } catch {
            guard encrypting else { return .success(nil) }
            return .failure(Refusal(message: String(localized: "An encrypted DCP must be signed, and this Mac's signer could not be used: \(error.localizedDescription) Fix it in Manage Signer…, or turn encryption off.")))
        }
    }

    static func attach(to requests: [DCPPackageWriter.Request], needed: Bool, encrypting: Bool,
                       obtain: () throws -> DCPSigner) -> Result<[DCPPackageWriter.Request], Refusal> {
        resolve(needed: needed, encrypting: encrypting, obtain: obtain).map { signer in
            requests.map { var request = $0; request.signer = signer; return request }
        }
    }
}

/// "Encrypt DCP at Export" as a checkmarked menu item. Package-wide, and
/// said so: the writer encrypts every track file a package writes, and has
/// no per-asset choice to offer.
struct EncryptAtExportMenuItem: View {
    @ObservedObject var model: AlphaDCPModel

    var body: some View {
        Toggle(isOn: Binding(get: { model.encryptsAtExport },
                             set: { model.encryptsAtExport = $0 })) {
            Label("Encrypt DCP at Export (All Assets)", systemImage: "lock")
        }
        .disabled(!model.isLoaded)
    }
}

/// The chip on an asset, a reel slot or a CPL that the export will encrypt.
///
/// An "AES" chip in the accent rather than a bare padlock: the padlock beside
/// a CPL and the key ID beside an asset already mean "this source IS
/// encrypted", which is about the package that was opened. This one is about
/// the package that will be written.
struct ExportEncryptionBadge: View {
    enum Style { case encrypted, refused }
    var style: Style = .encrypted

    @Environment(\.consoleAccent) private var accent

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: style == .encrypted ? "lock.fill" : "lock.trianglebadge.exclamationmark")
                .font(.system(size: 8, weight: .bold))
            Text(verbatim: "AES")
                .font(Theme.mono(9, weight: .semibold))
        }
        .foregroundStyle(colour)
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(colour.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(colour.opacity(0.45), lineWidth: 1))
        .fixedSize()
        .help(style == .encrypted
              ? Text("Encrypted at export (AES-128). A KDM is needed to play the package; its content keys are written to a .dcpdig key file.")
              : Text("Marked to be encrypted at export, but an InterOp package cannot be encrypted. Switch the standard to SMPTE, or turn encryption off."))
    }

    private var colour: Color {
        style == .encrypted ? accent.color : Theme.warning
    }
}
