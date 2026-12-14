import Foundation
import AlphaSubDCPRead

// MARK: - The facility's folder of key files
//
// A facility keeps every encrypted package's .dcpdig in one place — a folder
// per film on a shared drive — rather than beside each package, which moves
// to a drive, a server, a lab. This is that folder, as a key source: when an
// encrypted DCP is opened, checked or issued for, its keys are looked for
// in it (subfolders included) after the session, the files beside the
// package and the keystore. Nothing is copied out of it; a key file that
// actually opens something is kept in the keystore, as any other is.
//
// The folder is Key Management ▸ Shared library ▸ Key files, and only what
// the operator chose there. Unset, it used to fall back to the library's
// backup folder — typically one a cloud client syncs off-site, which made a
// folder anyone with access to that cloud account could drop key files into
// a source of keys the keystore then kept (security review 2026-12-01,
// DCP-M2). A station that already relied on the fallback keeps that folder,
// stated once at launch (`stateInheritedFolder`); a new one starts with none.

/// The three calls the key-files settings make, so a test can hand in a
/// dictionary instead of a preferences file.
protocol DigestLibraryDefaults: AnyObject {
    func string(forKey defaultName: String) -> String?
    func bool(forKey defaultName: String) -> Bool
    func set(_ value: Any?, forKey defaultName: String)
}

extension UserDefaults: DigestLibraryDefaults {}

enum DCPDigestLibrary {

    static let folderPathKey = "KeyLibrary.digestFolderPath"
    static let backupFolderPathKey = "KeyLibrary.backupFolderPath"
    /// Set once the inherited default has been stated (or found absent).
    static let inheritedFolderStatedKey = "KeyLibrary.digestFolderInheritedStated"

    /// The folder searched, or nil when there is none.
    static var folder: URL? {
        get { folder(in: UserDefaults.standard) }
        set { UserDefaults.standard.set(newValue?.path, forKey: folderPathKey) }
    }

    static func folder(in defaults: DigestLibraryDefaults) -> URL? {
        guard let path = defaults.string(forKey: folderPathKey), !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Once per station: a station that searched the backup folder because no
    /// key-files folder was set goes on searching it — now as its stated
    /// choice, visible and changeable in Key Management — and nothing in it
    /// moves. A station without a backup folder states nothing, and a backup
    /// folder chosen later is no longer a key source by default.
    static func stateInheritedFolder(defaults: DigestLibraryDefaults = UserDefaults.standard) {
        guard !defaults.bool(forKey: inheritedFolderStatedKey) else { return }
        defaults.set(true, forKey: inheritedFolderStatedKey)
        guard (defaults.string(forKey: folderPathKey) ?? "").isEmpty,
              let backup = defaults.string(forKey: backupFolderPathKey), !backup.isEmpty else { return }
        defaults.set(backup, forKey: folderPathKey)
    }

    /// One indexed key file.
    struct Entry: Sendable, Equatable {
        var url: URL
        var title: String
        var keyIDs: Set<UUID>
        var keyCount: Int
    }

    /// Key bundles from the folder that hold one of `needed`.
    static func bundles(covering needed: Set<UUID>, in folder: URL? = folder) -> [(url: URL, bundle: DCPKeyBundle)] {
        guard let folder, !needed.isEmpty else { return [] }
        return index(of: folder)
            .filter { !$0.keyIDs.isDisjoint(with: needed) }
            .compactMap { entry in (try? DCPKeyBundle.loadAny(from: entry.url)).map { (entry.url, $0) } }
    }

    /// Every key file in the folder, read once and re-read only when it
    /// changes on disk.
    static func index(of folder: URL) -> [Entry] {
        let files = keyFiles(in: folder)
        return cache.entries(for: files)
    }

    /// The .dcpdig and .keys.json files under `folder`, a few levels deep:
    /// a folder per film, perhaps one per version inside it. Packages and
    /// hidden folders are not entered.
    static func keyFiles(in folder: URL, maxDepth: Int = 4) -> [(url: URL, modified: Date)] {
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: folder,
                                         includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
                                         options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var out: [(URL, Date)] = []
        let base = folder.standardizedFileURL.pathComponents.count
        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey])
            if values?.isDirectory == true {
                // A DCP folder holds no digest worth reading, and an MXF-heavy
                // folder on a cloud drive is slow to list.
                if url.standardizedFileURL.pathComponents.count - base >= maxDepth
                    || fm.fileExists(atPath: url.appendingPathComponent("ASSETMAP.xml").path)
                    || fm.fileExists(atPath: url.appendingPathComponent("ASSETMAP").path) {
                    walker.skipDescendants()
                }
                continue
            }
            let name = url.lastPathComponent.lowercased()
            guard name.hasSuffix(".dcpdig") || name.hasSuffix(".keys.json") else { continue }
            out.append((url, values?.contentModificationDate ?? .distantPast))
        }
        return out
    }

    private static let cache = IndexCache()

    final class IndexCache: @unchecked Sendable {
        private var entries: [String: (modified: Date, entry: Entry?)] = [:]
        private let lock = NSLock()

        func entries(for files: [(url: URL, modified: Date)]) -> [Entry] {
            files.compactMap { file -> Entry? in
                lock.lock()
                if let cached = entries[file.url.path], cached.modified == file.modified {
                    lock.unlock()
                    return cached.entry
                }
                lock.unlock()
                let entry = (try? DCPKeyBundle.loadAny(from: file.url)).map { bundle in
                    Entry(url: file.url, title: bundle.contentTitle,
                          keyIDs: Set(bundle.keys.compactMap { UUID(uuidString: Self.bare($0.keyID)) }),
                          keyCount: bundle.keys.count)
                }
                lock.lock()
                entries[file.url.path] = (file.modified, entry)
                lock.unlock()
                return entry
            }
        }

        static func bare(_ urn: String) -> String {
            urn.lowercased().hasPrefix("urn:uuid:") ? String(urn.dropFirst(9)) : urn
        }
    }
}
