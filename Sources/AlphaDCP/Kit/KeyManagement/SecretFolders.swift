import Foundation
import Darwin
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite

// MARK: - Folders only their owner may read
//
// The signer's private keys (`DCPSigner/`), every content key this Mac made or
// was given (`DCPKeys/`) and sound decrypted from encrypted packages
// (`DCPMedia/`) were written with the default umask: folders 0755, files
// 0644, so any other account on the Mac could copy the key that signs every
// package and the keys that unlock every encrypted one (security review
// 2026-12-01, DCP-M2).
//
// AlphaShared now creates them owner-only and repairs them when it first uses
// them; this repairs whatever an older build left, at launch, whichever
// AlphaShared this app is built against. Nothing is moved or deleted: group
// and other permissions are removed, owner permissions kept.

public enum SecretFolders {

    /// Signer store, content-key store, decrypted-media cache.
    public static var all: [URL] {
        [DCPSigner.storeDirectory,
         DCPKeyBundle.keystoreDirectory,
         AppPaths.applicationSupportDirectory.appendingPathComponent("DCPMedia", isDirectory: true)]
    }

    /// Strips group and other permissions from each existing folder and from
    /// everything beneath it, never following a symbolic link. Returns how
    /// many items changed.
    @discardableResult
    public static func repair(_ folders: [URL] = all) -> Int {
        var changed = 0
        for folder in folders where FileManager.default.fileExists(atPath: folder.path) {
            if ownerOnly(folder.path) { changed += 1 }
            guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
            else { continue }
            for case let url as URL in walker where ownerOnly(url.path) { changed += 1 }
        }
        return changed
    }

    /// Clears group/other bits on `path` itself — not on a link's target.
    private static func ownerOnly(_ path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) != S_IFLNK else { return false }
        let mode = info.st_mode & 0o7777
        let wanted = mode & ~mode_t(0o077)
        return wanted != mode && chmod(path, wanted) == 0
    }
}
