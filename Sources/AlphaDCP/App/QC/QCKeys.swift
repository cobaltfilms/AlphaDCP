import AppKit
import UniformTypeIdentifiers
import AlphaSubDCPRead
import AlphaSubDCPWrite

// MARK: - The keys of the package being checked
//
// Encrypted essence can only be inspected with its content keys: without
// them the picture frames and the subtitle documents are reported as not
// checked. Before a QC starts, the keys the package's CPLs name are looked
// for where they usually are — the session, the key file written beside the
// package at export, the keystore — and only what is still missing is asked
// for: the package's .dcpdig, a .keys.json, or a KDM for this installation.

enum QCKeys {

    /// Every KeyId the CPLs of the package at `packageURL` name. Read from
    /// the CPL XML directly: it is the CPL's own statement that an asset is
    /// encrypted, and needs no MXF opened.
    static func requiredKeyIDs(packageURL: URL) -> Set<UUID> {
        let files = (try? FileManager.default.contentsOfDirectory(at: packageURL,
                                                                  includingPropertiesForKeys: nil)) ?? []
        var ids: Set<UUID> = []
        for url in files where url.pathExtension.lowercased() == "xml" {
            guard let data = try? Data(contentsOf: url), data.count < 20_000_000,
                  let text = String(data: data, encoding: .utf8),
                  text.contains("CompositionPlaylist") else { continue }
            ids.formUnion(keyIDs(inCPL: text))
        }
        return ids
    }

    /// The `KeyId` values of one CPL document.
    static func keyIDs(inCPL text: String) -> Set<UUID> {
        let pattern = #"<(?:[A-Za-z0-9]+:)?KeyId>\s*(?:urn:uuid:)?([0-9A-Fa-f-]{36})\s*</"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return Set(regex.matches(in: text, range: range).compactMap { match in
            Range(match.range(at: 1), in: text).flatMap { UUID(uuidString: String(text[$0])) }
        })
    }

    /// Key files that sit with a package: the .dcpdig and .keys.json written
    /// beside it at export, or dropped inside it.
    static func keyFilesNear(packageURL: URL) -> [URL] {
        let fm = FileManager.default
        let places = [packageURL.deletingLastPathComponent(), packageURL]
        return places.flatMap { dir -> [URL] in
            ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []).filter {
                let name = $0.lastPathComponent.lowercased()
                return name.hasSuffix(".dcpdig") || name.hasSuffix(".keys.json")
            }
        }
    }

    /// The keys found without asking, for `needed`: the session's, those of
    /// the key files near the package, the keystore's.
    static func resolve(needed: Set<UUID>, session: [UUID: Data], packageURL: URL)
        -> (keys: [UUID: Data], source: String?) {
        var keys = session.filter { needed.contains($0.key) }
        var source: String? = keys.isEmpty ? nil : String(localized: "the open project")
        if keys.count < needed.count {
            // No essence map here (the QC reads the CPL text, not the
            // package): where key files disagree about a KeyId it is left
            // without a key, never given the first file's value.
            let near = keyFilesNear(packageURL: packageURL).compactMap { url in
                (try? DCPKeyBundle.loadAny(from: url)).map { DCPContentKeyResolver.Source(bundle: $0, url: url) }
            }
            let merged = DCPContentKeys.merging(near, into: keys, needing: needed)
            if merged.added > 0 { source = String(localized: "the key file beside the package") }
            keys = merged.keys
        }
        if keys.count < needed.count {
            let merged = DCPContentKeys.merging(DCPContentKeyResolver.keystoreSources(), into: keys, needing: needed)
            if merged.added > 0 { source = source ?? String(localized: "the keystore") }
            keys = merged.keys
        }
        if keys.count < needed.count {
            let missing = needed.filter { keys[$0] == nil }
            let library = DCPDigestLibrary.bundles(covering: Set(missing))
            let merged = DCPContentKeys.merging(library.map(\.bundle), into: keys, needing: needed)
            if merged.added > 0 {
                source = source ?? String(localized: "the key files library")
                // Kept, as a key file that opened something always is.
                library.forEach { DCPContentKeys.keep($0.bundle, opening: merged.opened) }
            }
            keys = merged.keys
        }
        return (keys, source)
    }

    /// Asks for the package's key file. Returns the keys it holds for
    /// `needed` (possibly none: a file for another package), or nil when the
    /// user chose not to give one. A key file that opens something is kept in
    /// the keystore, as unlocking a package on import does.
    @MainActor
    static func ask(packageURL: URL, needed: Set<UUID>, have: [UUID: Data]) -> [UUID: Data]? {
        let panel = NSOpenPanel()
        panel.message = String(localized: "\u{201C}\(packageURL.lastPathComponent)\u{201D} is encrypted. Choose its key file — the .dcpdig written at export, an easyDCP .dcpdig digest, or a KDM addressed to this installation — so the QC can inspect the picture and subtitles. Cancel checks it without them.")
        panel.prompt = String(localized: "Use Keys")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        var types: [UTType] = [.json, .xml]
        if let dcpdig = UTType(filenameExtension: "dcpdig") { types.append(dcpdig) }
        if let kdm = UTType(filenameExtension: "kdm") { types.append(kdm) }
        panel.allowedContentTypes = types
        panel.directoryURL = packageURL.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        guard let bundle = loadBundle(url) else { return have }
        let merged = DCPContentKeys.merging([bundle], into: have, needing: needed)
        if merged.added > 0 { DCPContentKeys.keep(bundle, opening: merged.opened) }
        return merged.keys
    }

    /// A .dcpdig / .keys.json, or a KDM addressed to this installation.
    static func loadBundle(_ url: URL) -> DCPKeyBundle? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if DCPKDMParser.looksLikeKDM(data) {
            return try? DCPKDMParser.parse(url: url, signer: DCPSigner.shared()).bundle
        }
        return try? DCPKeyBundle.loadAny(from: url)
    }
}
