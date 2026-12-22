import Foundation
import SwiftUI
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaDCPKit

// MARK: - Key Management: the state the four tabs share
//
// The tabs are four views of one job. The address book says who receives
// keys, the key library says which keys there are, the issue page puts the two
// together, and the history says what went out. "Issue KDMs from this DKDM" on
// one tab and "issue again" on another both land on the issue page with its
// fields filled — so the request travels through here rather than through a
// chain of bindings.

@MainActor
final class KeyManagementModel: ObservableObject {

    enum Tab: Hashable { case issue, sites, keys, history }

    @Published var tab: Tab = .issue
    /// Set by another tab; consumed once by the issue page.
    @Published var pendingRequest: IssueRequest?

    let store: KeyLibraryStore
    /// What keeps `store` in step with a shared folder and backed up.
    let sync: KeyLibrarySyncController
    /// The signer store whose leaf decides which DKDMs open here. Tests pass
    /// a temporary folder; nil is the real one.
    private let signerDirectory: URL?
    private var signerObserver: NSObjectProtocol?

    /// - Parameter sync: nil uses the app's controller for the app's own
    ///   store. Any other store gets a controller of its own with settings
    ///   that start empty, so a throwaway library — a test's, a preview's —
    ///   is never synced into the folder this station really shares.
    init(store: KeyLibraryStore? = nil, signerDirectory: URL? = nil,
         sync: KeyLibrarySyncController? = nil) {
        let store = store ?? .shared
        self.store = store
        if let sync {
            self.sync = sync
        } else if store === KeyLibraryStore.shared {
            self.sync = .shared
        } else {
            self.sync = KeyLibrarySyncController(store: store, defaults: Self.unsharedDefaults())
        }
        self.signerDirectory = signerDirectory
        signerObserver = NotificationCenter.default.addObserver(
            forName: .dcpSignerDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshStationSigner() }
        }
    }

    /// An empty settings domain, emptied again each time: nothing in it
    /// survives to point another throwaway library at a real folder.
    private static func unsharedDefaults() -> UserDefaults {
        let name = "AlphaDCP.KeyManagement.unshared"
        guard let defaults = UserDefaults(suiteName: name) else { return UserDefaults() }
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    deinit {
        if let signerObserver { NotificationCenter.default.removeObserver(signerObserver) }
    }

    // MARK: This station's signer

    /// Kept between reads — the DKDM list asks for every row on every
    /// redraw — but only as long as leaf.pem is the file it was read from.
    /// The signer sheet says when it replaces the signer, but `DCPSigner`
    /// itself does not: the first signed export or DKDM import on a new
    /// station creates one, and a leaf near the end of its life is renewed
    /// in place. A cache that waited to be told would go on calling this
    /// station's own DKDMs "addressed to another signer". Checking the
    /// file's inode, size and date is a stat, not a parse.
    private var cachedSigner: (file: SignerFileStamp?, identity: SignerIdentity?)?

    private struct SignerFileStamp: Equatable {
        var fileNumber: UInt64
        var size: UInt64
        var modified: Date
    }

    private var signerLeafURL: URL {
        (signerDirectory ?? DCPSigner.storeDirectory).appendingPathComponent("leaf.pem")
    }

    private func signerFileStamp() -> SignerFileStamp? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: signerLeafURL.path),
              let number = (a[.systemFileNumber] as? NSNumber)?.uint64Value,
              let size = (a[.size] as? NSNumber)?.uint64Value,
              let modified = a[.modificationDate] as? Date else { return nil }
        return SignerFileStamp(fileNumber: number, size: size, modified: modified)
    }

    var stationSigner: SignerIdentity? {
        let stamp = signerFileStamp()
        if let cachedSigner, cachedSigner.file == stamp { return cachedSigner.identity }
        let identity = SignerIdentity.installed(inSignerDirectory: signerDirectory ?? DCPSigner.storeDirectory)
        cachedSigner = (stamp, identity)
        return identity
    }

    func refreshStationSigner() {
        cachedSigner = nil
        objectWillChange.send()
    }

    /// Whether a DKDM in the (possibly shared) library is addressed to the
    /// signer installed on this station.
    func recipientMatch(_ dkdm: ReceivedDKDM) -> SignerIdentity.Match {
        dkdm.recipientMatch(stationSigner)
    }

    /// How many DKDMs in the library this station's signer cannot open.
    var dkdmsForAnotherSigner: Int {
        store.library.receivedDKDMs.filter { recipientMatch($0) == .anotherSigner }.count
    }

    /// What the issue page should be filled with.
    struct IssueRequest: Equatable {
        var source: KeySourceRef?
        var kind: IssuedKeyRecord.Kind = .kdm
        var deviceIDs: Set<UUID> = []
        /// Same length as the run being repeated, starting now.
        var duration: TimeInterval?
        /// Said on the issue page when it is filled — why the key source
        /// could not be filled in, for one.
        var notice: String?
    }

    func issue(_ request: IssueRequest) {
        pendingRequest = request
        tab = .issue
    }

    // MARK: Key sources

    /// Where a KDM's keys come from.
    enum KeySourceRef: Hashable {
        /// A digest — `.dcpdig` or `.keys.json` — anywhere on disk, including
        /// the content-key store.
        case digest(URL)
        /// A DKDM addressed to this installation, kept in the library.
        case dkdm(UUID)
    }

    struct KeySourceItem: Identifiable, Hashable {
        var ref: KeySourceRef
        var title: String
        var detail: String
        var id: KeySourceRef { ref }
    }

    /// Digests in the content-key store, as issue sources. Local and quick;
    /// `storedDigestsWithKeyFilesFolder()` adds the facility's folder.
    ///
    /// A digest made by importing a DKDM is left out: the DKDM is listed in
    /// its place, because issuing from the bare keys would ignore the window
    /// the distributor set — and a KDM may not outlive the DKDM behind it.
    func storedDigests() -> [KeySourceItem] {
        let dir = DCPKeyBundle.keystoreDirectory
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        let dkdmCPLs = cplsCoveredByDKDMs()
        var out: [KeySourceItem] = []
        for name in names.sorted() where name.hasSuffix(".dcpdig") || name.hasSuffix(".keys.json") {
            let url = dir.appendingPathComponent(name)
            guard let bundle = try? DCPKeyBundle.loadAny(from: url), !bundle.keys.isEmpty else { continue }
            let cpls = Set(bundle.keys.map { Self.bareUUID($0.cplID) })
            if !dkdmCPLs.isEmpty, cpls.isSubset(of: dkdmCPLs) { continue }
            let cplText = "\(cpls.count)"
            let keyText = "\(bundle.keys.count)"
            out.append(KeySourceItem(
                ref: .digest(url), title: bundle.contentTitle,
                detail: String(localized: "\(cplText) composition(s) · \(keyText) key(s) · \(name)")))
        }
        return out
    }

    /// `storedDigests()`, then the facility's folder of key files: a film
    /// already in the keystore is listed once.
    ///
    /// The folder is read off the main actor. It is often on a cloud drive
    /// that fetches each file on first read, seconds a file, and reading
    /// it here froze the app for minutes the moment Key Management
    /// opened, so the window never appeared.
    func storedDigestsWithKeyFilesFolder() async -> [KeySourceItem] {
        var out = storedDigests()
        guard let folder = DCPDigestLibrary.folder else { return out }
        let entries = await Task.detached(priority: .userInitiated) {
            DCPDigestLibrary.index(of: folder)
        }.value
        let stored = Set(out.map(\.title))
        for entry in entries where entry.keyCount > 0 && !stored.contains(entry.title) {
            let keyText = "\(entry.keyCount)"
            let name = entry.url.lastPathComponent
            out.append(KeySourceItem(
                ref: .digest(entry.url), title: entry.title,
                detail: String(localized: "\(keyText) key(s) · \(name) · key files folder")))
        }
        return out
    }

    /// The compositions whose keys on this Mac a DKDM stands in for.
    ///
    /// Every DKDM received at THIS station covers its composition, whatever
    /// signer is installed now: its keys went into this Mac's content-key
    /// store when it was imported, and they are still bound by its window
    /// after the facility aligned its stations on one signer and this one
    /// stopped matching. A DKDM this station can open covers its
    /// composition too. Only one received at another station of a shared
    /// library, and addressed to a signer this one does not hold, replaces
    /// nothing here: it was never decrypted here, so a digest for its
    /// composition is this station's own — the package it encrypted — and
    /// hiding it would leave the composition with no source at all.
    func cplsCoveredByDKDMs() -> Set<String> {
        Set(store.library.receivedDKDMs
            .filter { $0.receivedBy == store.station || recipientMatch($0) != .anotherSigner }
            .map { $0.cplID.uuidString.lowercased() })
    }

    /// DKDMs this station can issue from. One addressed to another signer —
    /// received at another station of a shared library — is left out: it
    /// would only fail once the operator had filled in the whole run.
    func dkdmSources() -> [KeySourceItem] {
        store.library.receivedDKDMs.filter { recipientMatch($0) != .anotherSigner }.map { dkdm in
            KeySourceItem(ref: .dkdm(dkdm.id), title: dkdm.contentTitle,
                          detail: "DKDM · " + Self.windowText(dkdm.notBefore, dkdm.notAfter))
        }
    }

    /// The keys, and the window they may be issued for.
    struct LoadedSource {
        var bundle: DCPKeyBundle
        var name: String
        var path: String
        /// Set for a DKDM: every KDM issued from it must fit inside.
        var window: ClosedRange<Date>?
    }

    func load(_ ref: KeySourceRef) throws -> LoadedSource {
        switch ref {
        case .digest(let url):
            var file = url
            if Self.isDirectory(url) {
                // A package folder: its key file is the sibling written at
                // export time, which is guaranteed to match its CPL ids.
                let digest = url.deletingLastPathComponent()
                    .appendingPathComponent(DCPKeyBundle.digestFilename(for: url.lastPathComponent))
                let legacy = url.deletingLastPathComponent()
                    .appendingPathComponent(DCPKeyBundle.filename(for: url.lastPathComponent))
                if FileManager.default.fileExists(atPath: digest.path) { file = digest }
                else if FileManager.default.fileExists(atPath: legacy.path) { file = legacy }
                else { throw SourceError.noKeyFileBeside(url.lastPathComponent) }
            }
            // A KDM chosen as a file is a DKDM: keep it, then use it as one.
            if let data = try? Data(contentsOf: file), DCPKDMParser.looksLikeKDM(data) {
                let record = try importDKDM(at: file)
                return try load(.dkdm(record.id))
            }
            let bundle = try DCPKeyBundle.loadAny(from: file)
            return LoadedSource(bundle: bundle, name: file.lastPathComponent, path: file.path)
        case .dkdm(let id):
            guard let record = store.library.receivedDKDMs.first(where: { $0.id == id }) else {
                throw SourceError.missingDKDM
            }
            // Said plainly rather than as the parser's decryption failure.
            if recipientMatch(record) == .anotherSigner {
                throw SourceError.addressedToAnotherSigner(record.recipientSubject)
            }
            let url = store.fileURL(for: record)
            let parsed = try DCPKDMParser.parse(url: url, signer: DCPSigner.shared())
            return LoadedSource(bundle: parsed.bundle, name: record.originalFilename,
                                path: url.path,
                                window: parsed.notValidBefore...parsed.notValidAfter)
        }
    }

    enum SourceError: LocalizedError, Equatable {
        case noKeyFileBeside(String)
        case missingDKDM
        /// Received at another station, for a signer this one does not hold.
        case addressedToAnotherSigner(String)
        var errorDescription: String? {
            switch self {
            case .addressedToAnotherSigner(let subject):
                return Self.anotherSignerMessage(subject)
            case .noKeyFileBeside(let name):
                return String(localized: "No key file beside \(name). An encrypted export writes one next to the package.")
            case .missingDKDM:
                return String(localized: "That DKDM is no longer in the library.")
            }
        }

        static func anotherSignerMessage(_ subject: String) -> String {
            let subjectText = subject
            return String(localized: "Addressed to \(subjectText). Import that signer on this station to open it.")
        }
    }

    /// Why `ref` cannot be issued from on this station, when the reason is
    /// known before anything is read: a DKDM addressed to another signer.
    func refusal(for ref: KeySourceRef?) -> String? {
        guard case .dkdm(let id)? = ref,
              let record = store.library.receivedDKDMs.first(where: { $0.id == id }),
              recipientMatch(record) == .anotherSigner else { return nil }
        return SourceError.anotherSignerMessage(record.recipientSubject)
    }

    // MARK: Receiving DKDMs

    /// Keeps a DKDM addressed to this installation, and puts its keys in the
    /// content-key store so the package it unlocks opens here too — exactly
    /// what File ▸ Import KDM… has always done with them.
    @discardableResult
    func importDKDM(at url: URL) throws -> ReceivedDKDM {
        let signer = try DCPSigner.shared()
        var bundle: DCPKeyBundle?
        let (record, _) = try store.addReceivedDKDM(at: url) { url in
            let parsed = try DCPKDMParser.parse(url: url, signer: signer)
            bundle = parsed.bundle
            return KeyLibraryStore.DKDMSummary(
                contentTitle: parsed.contentTitle, cplID: parsed.cplID,
                notBefore: parsed.notValidBefore, notAfter: parsed.notValidAfter,
                keyCount: parsed.keyCount, recipientSubject: parsed.recipientSubjectName)
        }
        try? bundle?.saveToKeystore()
        return record
    }

    // MARK: Helpers

    static func bareUUID(_ text: String) -> String {
        text.replacingOccurrences(of: "urn:uuid:", with: "").lowercased()
    }

    static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        _ = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        return isDir.boolValue
    }

    static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    static func windowText(_ from: Date, _ to: Date) -> String {
        "\(dayFormatter.string(from: from)) → \(dayFormatter.string(from: to))"
    }

    static func describe(_ finding: KeyIssueCheck.Finding) -> String {
        switch finding.reason {
        case .windowEmpty:
            return String(localized: "The validity window ends before it starts.")
        case .certificateExpired(let on):
            let date = dayFormatter.string(from: on)
            return String(localized: "Certificate expired on \(date) — ask the cinema for its new one.")
        case .certificateNotYetValid(let until):
            let date = dayFormatter.string(from: until)
            return String(localized: "Certificate is not valid until \(date).")
        case .certificateEndsDuringWindow(let on):
            let date = dayFormatter.string(from: on)
            return String(localized: "Certificate expires on \(date), before the window ends — the keys stop working then.")
        case .certificateIsAuthority:
            return String(localized: "This is a certificate authority, not a projector.")
        case .startsBeforeSource(let start):
            let date = dayFormatter.string(from: start)
            return String(localized: "Starts before the DKDM does (\(date)).")
        case .endsAfterSource(let end):
            let date = dayFormatter.string(from: end)
            return String(localized: "Ends after the DKDM does (\(date)).")
        }
    }

    static func expiryText(_ info: CertificateInfo) -> (String, Color) {
        let date = info.notAfter.map { dayFormatter.string(from: $0) } ?? "—"
        switch info.expiry() {
        case .valid: return (date, .secondary)
        case .expiresSoon(let days):
            let dayText = "\(days)"
            return (String(localized: "\(date) (in \(dayText) days)"), .orange)
        case .expired: return (String(localized: "\(date) (expired)"), .red)
        case .notYetValid: return (String(localized: "not yet valid"), .orange)
        case .unknown: return ("—", .secondary)
        }
    }
}
