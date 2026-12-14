import XCTest
@testable import AlphaDCPKit

/// Key and media folders an older build left world-readable are made
/// owner-only at launch (security review 2026-12-01, DCP-M2: DCPSigner/ was
/// 0755 with leaf.key 0644, and every .dcpdig in DCPKeys/ 0644).
final class SecretFoldersTests: XCTestCase {

    private func mode(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    func testRepairMakesFoldersAndFilesOwnerOnlyWithoutFollowingLinks() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("secret-folders-\(UUID().uuidString)")
        addTeardownBlock { try? fm.removeItem(at: root) }
        let signer = root.appendingPathComponent("DCPSigner")
        let keys = root.appendingPathComponent("DCPKeys")
        let media = root.appendingPathComponent("DCPMedia/abc")
        for folder in [signer, keys, media] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        let leaf = signer.appendingPathComponent("leaf.key")
        let digest = keys.appendingPathComponent("FILM_FTR.dcpdig")
        let wav = media.appendingPathComponent("decrypt.wav")
        let outside = root.appendingPathComponent("outside.txt")
        for file in [leaf, digest, wav, outside] { try Data("x".utf8).write(to: file) }
        try fm.createSymbolicLink(at: keys.appendingPathComponent("link.dcpdig"), withDestinationURL: outside)
        for (url, m) in [(signer, 0o755), (keys, 0o755), (media, 0o755), (leaf, 0o644),
                         (digest, 0o644), (wav, 0o644), (outside, 0o644)] {
            try fm.setAttributes([.posixPermissions: m], ofItemAtPath: url.path)
        }

        let changed = SecretFolders.repair([signer, keys, root.appendingPathComponent("DCPMedia"),
                                            root.appendingPathComponent("missing")])
        XCTAssertEqual(changed, 7)
        for folder in [signer, keys, media] { XCTAssertEqual(try mode(folder), 0o700) }
        for file in [leaf, digest, wav] { XCTAssertEqual(try mode(file), 0o600) }
        XCTAssertEqual(try mode(outside), 0o644, "a link's target is not ours to change")
        XCTAssertEqual(SecretFolders.repair([signer, keys]), 0, "a second pass changes nothing")
    }
}
