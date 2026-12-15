//
//  ContentKeys.swift
//
//  Whether a composition's essence is encrypted, whether we hold the AES keys
//  to open it, and how a key file gets from the Finder into the session.
//
//  The rules are pure and live in `DCPContentKeys` so they can be tested; the
//  model extension underneath is the panel/drop/keystore glue.
//
//  Keys are held for the SESSION only and never written into the project file.
//  A .alphadcp is something you hand to a colleague; an AES content key is the
//  one thing that must not travel with it. The consequence is that reopening a
//  project has to find the keys again, which is what `resolveContentKeys` does
//  — sibling key files first, then the keystore.
//

import Foundation
import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AlphaSubCore
import AlphaSubDCPRead
import AlphaDCPKit

/// What the lock badge in the Compositions navigator is showing.
enum DCPEncryptionState: Equatable {
    /// No asset on this composition is encrypted. No badge.
    case clear
    /// Encrypted, and at least one key is missing — nothing will decrypt.
    case locked(missing: Int)
    /// Encrypted, and every referenced KeyId resolves.
    case unlocked

    var isEncrypted: Bool { self != .clear }
}

/// Pure rules for content-key resolution.
enum DCPContentKeys {

    /// Every KeyId the composition's picture, sound and subtitle assets name.
    ///
    /// A KeyId on the asset is the CPL's own statement that the essence is
    /// encrypted — there is nothing else to consult, and no need to open a
    /// single MXF to find out.
    static func requiredKeyIDs(of composition: DCPComposition) -> Set<UUID> {
        Set(composition.reels
            .flatMap { [$0.picture, $0.sound, $0.subtitle] }
            .compactMap { $0?.keyID })
    }

    static func requiredKeyIDs(of compositions: [DCPComposition]) -> Set<UUID> {
        compositions.reduce(into: Set<UUID>()) { $0.formUnion(requiredKeyIDs(of: $1)) }
    }

    /// Locked/unlocked/clear for one composition, given the keys in hand.
    static func state(of composition: DCPComposition,
                      keys: [UUID: Data]) -> DCPEncryptionState {
        let needed = requiredKeyIDs(of: composition)
        guard !needed.isEmpty else { return .clear }
        let missing = needed.filter { keys[$0] == nil }.count
        return missing == 0 ? .unlocked : .locked(missing: missing)
    }

    /// Adds to `keys` every key from `bundles` that one of `needed` names.
    ///
    /// Deliberately narrow: only keys this package actually references are
    /// taken. A keystore accumulates every package ever encrypted on the
    /// machine, and folding all of it into the session would make "is this
    /// unlocked" unanswerable and hand the extractor keys for other films.
    ///
    /// Returns the merged set and how many NEW keys landed, so a caller can
    /// tell "that file unlocked three assets" from "that file was for a
    /// different DCP" — which is the only feedback that helps.
    ///
    /// Which value a KeyId gets is AlphaShared's `DCPContentKeyResolver`'s
    /// call, never the order of `sources` (security review 2026-12-02, M-1).
    /// A KeyId is public — it is in the CPL — so anyone can hand over a key
    /// file naming it with another value; taking the first bundle that
    /// answered let such a file lock a package on this Mac and put a wrong
    /// key into every KDM issued from the store. Values are tested against
    /// `essence` (the encrypted track files using each KeyId) when it is
    /// given: only the right key decrypts the check value. Where the essence
    /// cannot answer, a lone trusted value is used as before, and several
    /// values leave the KeyId without a key, reported in `conflicts`.
    static func merging(_ sources: [DCPContentKeyResolver.Source],
                        into keys: [UUID: Data],
                        needing needed: Set<UUID>,
                        essence: [UUID: [URL]] = [:]) -> Merged {
        var merged = Merged(keys: keys)
        let wanted = needed.filter { keys[$0] == nil }
        guard !wanted.isEmpty, !sources.isEmpty else { return merged }
        let resolution = DCPContentKeyResolver.resolve(needed: Set(wanted), sources: sources,
                                                       essence: essence)
        for (kid, value) in resolution.keys { merged.keys[kid] = value }
        merged.added = resolution.keys.count
        merged.opened = Set(resolution.keys.keys)
        merged.conflicts = resolution.conflicts
        merged.notOpening = resolution.noValueOpens
        return merged
    }

    static func merging(_ bundles: [DCPKeyBundle],
                        into keys: [UUID: Data],
                        needing needed: Set<UUID>,
                        essence: [UUID: [URL]] = [:]) -> Merged {
        merging(bundles.map { DCPContentKeyResolver.Source(bundle: $0) },
                into: keys, needing: needed, essence: essence)
    }

    /// What a merge did.
    struct Merged {
        var keys: [UUID: Data]
        /// How many KeyIds received a key.
        var added = 0
        /// The KeyIds that received one.
        var opened: Set<UUID> = []
        /// KeyIds the key files disagree about that the essence could not
        /// settle: left without a key.
        var conflicts: Set<UUID> = []
        /// KeyIds for which no value at hand decrypts the package's essence.
        var notOpening: Set<UUID> = []
    }

    /// The encrypted track files of `compositions`, per KeyId — the evidence
    /// that tells a right key from a wrong one.
    static func essence(of compositions: [DCPComposition]) -> [UUID: [URL]] {
        var out: [UUID: [URL]] = [:]
        for reel in compositions.flatMap(\.reels) {
            for asset in [reel.picture, reel.sound, reel.subtitle].compactMap({ $0 }) {
                guard let kid = asset.keyID, let path = asset.filePath, !path.isEmpty else { continue }
                let url = URL(fileURLWithPath: path)
                if !(out[kid] ?? []).contains(url) { out[kid, default: []].append(url) }
            }
        }
        return out
    }

    /// What a key file received from elsewhere may leave in this Mac's
    /// keystore: the keys that opened something here — nothing else it
    /// carried — under a package name that is a file name, not a path.
    ///
    /// Kept whole, a third-party .dcpdig, .keys.json or library file planted
    /// every key it held, for any title, under whatever name it gave itself
    /// (security review 2026-12-01, DCP-M3). AlphaShared's keystore now
    /// names files by package and CPL and never overwrites another title's;
    /// this is the caller's half. nil when none of its keys were needed.
    static func keepable(_ bundle: DCPKeyBundle, opening needed: Set<UUID>) -> DCPKeyBundle? {
        var kept = bundle
        kept.keys = bundle.keys.filter { key in
            UUID(uuidString: DCPDigestLibrary.IndexCache.bare(key.keyID)).map(needed.contains) ?? false
        }
        guard !kept.keys.isEmpty else { return nil }
        let printable = String(String.UnicodeScalarView(
            kept.packageName.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
        let name = (printable as NSString).lastPathComponent
        kept.packageName = (name.isEmpty || name == "." || name == ".." || name == "/") ? "Untitled" : name
        return kept
    }

    /// Stores `keepable(bundle, opening:)`, if anything is left of it.
    static func keep(_ bundle: DCPKeyBundle, opening needed: Set<UUID>) {
        try? keepable(bundle, opening: needed)?.saveToKeystore()
    }
}

// MARK: - Model glue

extension AlphaDCPModel {

    /// The badge state for one composition.
    func encryptionState(of composition: DCPComposition) -> DCPEncryptionState {
        DCPContentKeys.state(of: composition, keys: contentKeys)
    }

    /// True when any CPL in the project still needs a key. Drives whether the
    /// "Import Content Keys…" command is worth offering.
    var hasLockedComposition: Bool {
        guard let store else { return false }
        return store.project.compositions.contains {
            if case .locked = encryptionState(of: $0) { return true }
            return false
        }
    }

    /// Whether there is anything to hand to easyDCP: an encrypted project
    /// whose keys are actually loaded. Offering the command on a locked
    /// project would export an empty digest.
    var hasContentKeysToExport: Bool {
        let needed = requiredContentKeyIDs
        return !needed.isEmpty && needed.contains { contentKeys[$0] != nil }
    }

    /// Every KeyId this project's CPLs reference.
    private var requiredContentKeyIDs: Set<UUID> {
        guard let store else { return [] }
        return DCPContentKeys.requiredKeyIDs(of: store.project.compositions)
    }

    /// The project's encrypted track files per KeyId, to test key values on.
    private var contentKeyEssence: [UUID: [URL]] {
        guard let store else { return [:] }
        return DCPContentKeys.essence(of: store.project.compositions)
    }

    /// Ask for a `.keys.json` / `.dcpdig` and apply it.
    func importContentKeys() {
        let panel = NSOpenPanel()
        panel.message = String(localized: "Choose this DCP's key file — the .dcpdig written at export (.keys.json from earlier versions), or an easyDCP .dcpdig digest.")
        panel.prompt = String(localized: "Unlock")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        var types: [UTType] = [.json]
        if let dcpdig = UTType(filenameExtension: "dcpdig") { types.append(dcpdig) }
        panel.allowedContentTypes = types
        // Open where the keys almost certainly are: beside the package.
        if let path = store?.project.compositions.compactMap(\.packagePath).first {
            panel.directoryURL = URL(fileURLWithPath: path).deletingLastPathComponent()
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        applyContentKeyFile(at: url)
    }

    /// Load a key file and unlock whatever it covers.
    ///
    /// Shared by the menu command and the drop target on a CPL row, so both
    /// report the same things in the same words.
    @discardableResult
    func applyContentKeyFile(at url: URL) -> Bool {
        let needed = requiredContentKeyIDs
        guard !needed.isEmpty else {
            show(String(localized: "Nothing in this project is encrypted, so it needs no keys."), duration: 6)
            return false
        }
        let bundle: DCPKeyBundle
        do {
            bundle = try DCPKeyBundle.loadAny(from: url)
        } catch {
            warn(error.localizedDescription, duration: 8)
            return false
        }
        let result = DCPContentKeys.merging([bundle], into: contentKeys, needing: needed,
                                            essence: contentKeyEssence)
        let added = result.added
        guard added > 0 else {
            if !result.notOpening.isEmpty {
                // The KeyIds match but the values do not decrypt this
                // package: a key file for another master of the same title,
                // or a damaged one. Nothing is loaded or kept.
                warn(String(localized: "\(url.lastPathComponent) names this DCP's keys, but they don't decrypt its essence. Nothing was loaded."),
                     duration: 10)
                return false
            }
            // Naming the file matters: an operator with several packages open
            // in the Finder has usually grabbed the neighbouring film's keys.
            warn(String(localized: "\(url.lastPathComponent) doesn't contain this DCP's keys — none of its KeyIds match."),
                 duration: 8)
            return false
        }
        contentKeys = result.keys
        contentKeysSource = .file(url.lastPathComponent)
        // Only a bundle that actually opened something is worth keeping, and
        // only the keys of it that did. A keystore full of other packages'
        // keys makes every later lookup slower and tells the operator nothing.
        DCPContentKeys.keep(bundle, opening: result.opened)
        show(String(localized: "Unlocked \(added) encrypted asset(s)."), duration: 5)
        reloadPlaybackAfterUnlock()
        return true
    }

    /// Write a copy of this project's content keys in Fraunhofer's namespace,
    /// so easyDCP can open a package AlphaDCP encrypted.
    ///
    /// A COPY, and only on request. The file written beside a package at export
    /// time stays in our own documented format; this is a hand-off, and the
    /// operator saying "give me one easyDCP will read" is the only thing that
    /// produces it. Named `-easyDCP` by default for the same reason: two
    /// digests for one package that differ only in a namespace is exactly the
    /// pair you want distinguishable in a Finder window.
    ///
    /// The keys are the operator's own — this rewraps what their own export
    /// produced. Nothing is decrypted, obtained or worked around here; only the
    /// three lines that name the format differ.
    func exportContentKeysForEasyDCP() {
        guard let store else { return }
        let needed = requiredContentKeyIDs
        guard !needed.isEmpty else {
            show(String(localized: "Nothing in this project is encrypted, so there are no keys to export."), duration: 6)
            return
        }
        let available = needed.filter { contentKeys[$0] != nil }
        guard !available.isEmpty else {
            warn(String(localized: "This project's content keys aren't loaded, so there is nothing to export. Import them first."), duration: 8)
            return
        }

        let packageName = store.project.compositions.first?.title.isEmpty == false
            ? store.project.compositions[0].title
            : store.project.title
        let bundle = DCPKeyBundle(
            packageName: packageName,
            contentTitle: store.project.cplMetadata.contentTitleText ?? packageName,
            createdISO8601: ISO8601DateFormatter().string(from: Date()),
            keys: contentKeyBundleEntries(),
            isInterop: store.project.standard == .interop)

        let panel = NSSavePanel()
        panel.title = String(localized: "Export Content Keys for easyDCP")
        panel.message = String(localized: "Writes the same content keys in the Fraunhofer digest namespace that easyDCP reads. AlphaDCP's own .dcpdig beside the package is unchanged.")
        panel.nameFieldStringValue = packageName + "-easyDCP.dcpdig"
        if let dcpdig = UTType(filenameExtension: "dcpdig") { panel.allowedContentTypes = [dcpdig] }
        if let path = store.project.compositions.compactMap(\.packagePath).first {
            panel.directoryURL = URL(fileURLWithPath: path).deletingLastPathComponent()
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let xml = bundle.dcpDigXML(flavour: .easyDCPCompatible)
            try Data(xml.utf8).write(to: url)
            // Says how many, because a partial export — some keys loaded, some
            // not — is silent otherwise and the file looks complete.
            if available.count < needed.count {
                warn(String(localized: "Exported \(available.count) of \(needed.count) content keys — the rest aren't loaded."), duration: 8)
            } else {
                show(String(localized: "Exported \(available.count) content keys for easyDCP."), duration: 5)
            }
        } catch {
            warn(error.localizedDescription, duration: 8)
        }
    }

    /// The session's keys as bundle entries, carrying whatever reel and asset
    /// identity the compositions can supply so the digest keeps its structure.
    private func contentKeyBundleEntries() -> [DCPKeyBundle.Key] {
        guard let store else { return [] }
        var entries: [DCPKeyBundle.Key] = []
        for composition in store.project.compositions {
            for reel in composition.reels {
                let slots: [(DCPAssetRef?, String)] = [
                    (reel.picture, "MDIK"), (reel.sound, "MDAK"), (reel.subtitle, "MDSK"),
                ]
                for (asset, keyType) in slots {
                    guard let asset, let keyID = asset.keyID,
                          let key = contentKeys[keyID] else { continue }
                    entries.append(DCPKeyBundle.Key(
                        keyType: keyType,
                        keyID: keyID,
                        keyHex: key.map { String(format: "%02x", $0) }.joined(),
                        cplID: composition.uuid,
                        assetID: asset.uuid,
                        reelID: reel.uuid,
                        annotationText: asset.annotation,
                        cplName: composition.title))
                }
            }
        }
        return entries
    }

    /// Find the keys for an already-open project without asking.
    ///
    /// Called after a project is opened or a package imported. Keys are never
    /// saved into the project file, so a reopened project starts with none —
    /// and the package it points at usually has its `.keys.json` sitting right
    /// beside it, exactly where the exporter put it. Searching there (and then
    /// the keystore) means the common case never sees a dialogue at all.
    func resolveContentKeys() {
        let needed = requiredContentKeyIDs
        guard !needed.isEmpty, needed.contains(where: { contentKeys[$0] == nil }) else { return }

        // Siblings first and SEPARATELY, so the two sources can be told apart.
        // A file beside the package is specific to this DCP; the keystore is a
        // copy of every package ever encrypted on this Mac, which means moving
        // that file away does not lock the package here. An operator who tries
        // exactly that — as a test of whether the encryption works — has to be
        // told which one answered, or the app looks like it ignored them.
        var siblings: [(url: URL, bundle: DCPKeyBundle)] = []
        for path in Set((store?.project.compositions.compactMap(\.packagePath) ?? [])
                        + [store?.project.sourcePackagePath].compactMap { $0 }) {
            siblings += DCPPackageReader.siblingKeyBundles(near: URL(fileURLWithPath: path))
        }

        // Each source is resolved on its own, values tested against the
        // project's own track files; within one, a KeyId the files disagree
        // about and the essence cannot settle gets no key rather than the
        // first file's.
        let essence = contentKeyEssence
        let fromSiblings = DCPContentKeys.merging(
            siblings.map { DCPContentKeyResolver.Source(bundle: $0.bundle, url: $0.url) },
            into: contentKeys, needing: needed, essence: essence)
        contentKeys = fromSiblings.keys
        let stillMissing = needed.filter { contentKeys[$0] == nil }
        let fromStore = stillMissing.isEmpty
            ? DCPContentKeys.Merged(keys: contentKeys)
            : DCPContentKeys.merging(DCPContentKeyResolver.keystoreSources(),
                                     into: contentKeys, needing: Set(stillMissing), essence: essence)
        contentKeys = fromStore.keys
        // Last, the facility's folder of key files (Key Management ▸ Shared
        // library ▸ Key files).
        let notYet = needed.filter { contentKeys[$0] == nil }
        let library = notYet.isEmpty ? [] : DCPDigestLibrary.bundles(covering: Set(notYet))
        let fromLibrary = library.isEmpty
            ? DCPContentKeys.Merged(keys: contentKeys)
            : DCPContentKeys.merging(
                library.map { DCPContentKeyResolver.Source(bundle: $0.bundle, url: $0.url) },
                into: contentKeys, needing: Set(notYet), essence: essence)
        contentKeys = fromLibrary.keys
        if fromLibrary.added > 0 { library.forEach { DCPContentKeys.keep($0.bundle, opening: fromLibrary.opened) } }

        let unsettled = fromSiblings.conflicts.union(fromStore.conflicts).union(fromLibrary.conflicts)
            .filter { contentKeys[$0] == nil }
        if !unsettled.isEmpty {
            warn(String(localized: "Key files on this Mac give different values for \(unsettled.count) of this DCP's keys, and its essence can't settle which is right. Those keys were not loaded: open the package's own key file."),
                 duration: 12)
        }

        guard fromSiblings.added + fromStore.added + fromLibrary.added > 0 else { return }
        contentKeysSource = fromStore.added > 0
            ? .keystore
            : fromLibrary.added > 0
                ? .file(library.first?.url.lastPathComponent ?? "")
                : .file(siblings.first?.url.lastPathComponent ?? "")
    }

    /// Where the keys in hand came from, for the badge's tooltip and the
    /// unlock message. Nil when none are loaded.
    enum ContentKeySource: Equatable {
        case file(String)
        case keystore

        var description: String {
            switch self {
            case .file(let name):
                return String(localized: "unlocked by \(name)")
            case .keystore:
                // Named plainly, because it is the answer to "I moved the key
                // file away and it still opens".
                return String(localized: "unlocked from this Mac's key store")
            }
        }
    }

    /// Restart the open composition so newly-arrived keys are actually used.
    ///
    /// The extractor is handed its keys once, when playback starts. Unlocking
    /// a package that is already mounted therefore changes nothing on screen
    /// until it is re-opened — and "I loaded the keys and it still says the
    /// sound is encrypted" is the same dead end by another route.
    func reloadPlaybackAfterUnlock() {
        // Emptied for a locked CPL in view (`followSelectedComposition`): the
        // keys may be its own — it is followed again, and may be said again.
        if playingCompositionID == nil, emptiedByFollow != nil {
            if let selected = selectedCompositionID { lockedCompositionsNoted.remove(selected) }
            followSelectedComposition()
            return
        }
        guard let id = playingCompositionID,
              let composition = store?.project.compositions.first(where: { $0.uuid == id })
        else { return }
        queueSeek(playbackEngine.currentTime)
        startDCPPlayback(composition: composition)
    }
}
