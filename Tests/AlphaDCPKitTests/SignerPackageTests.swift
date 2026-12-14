import XCTest
@testable import AlphaDCPKit

/// The sealed file that carries a facility's signer from one station to
/// another. Everything runs on a throwaway chain made with OpenSSL in a
/// temporary folder; the real signer store is never read.
final class SignerPackageTests: XCTestCase {

    private var work: URL!
    private let fm = FileManager.default
    private let passphrase = "correct horse battery staple"

    override func setUpWithError() throws {
        work = fm.temporaryDirectory
            .appendingPathComponent("SignerPackageTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: work)
    }

    // MARK: Fixture

    @discardableResult
    private func openssl(_ args: [String]) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        p.arguments = args
        p.currentDirectoryURL = work
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }

    /// A signer store folder shaped like `DCPSigner`'s: root, intermediate,
    /// leaf and the leaf key. The certificates are not a real chain — the
    /// package never checks one, `DCPSigner.importChain` does.
    private func makeSignerDirectory() throws -> URL {
        let dir = work.appendingPathComponent("Signer", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, cn) in [("root", ".root.test"), ("intermediate", ".ca.test"), ("leaf", "CS.test.leaf")] {
            XCTAssertEqual(try openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes",
                                        "-keyout", "Signer/\(name).key", "-out", "Signer/\(name).pem",
                                        "-days", "30", "-subj", "/O=Test Facility/OU=Test/CN=\(cn)"]), 0, name)
        }
        // Only the leaf's private key belongs in the package.
        try fm.removeItem(at: dir.appendingPathComponent("root.key"))
        try fm.removeItem(at: dir.appendingPathComponent("intermediate.key"))
        return dir
    }

    private func contents() throws -> SignerPackage.Contents {
        try SignerPackage.Contents.read(fromSignerDirectory: makeSignerDirectory())
    }

    // MARK: Round trip

    func testASealedSignerOpensWithItsPassphraseUnchanged() throws {
        let original = try contents()
        let data = try SignerPackage.seal(original, passphrase: passphrase).encoded()

        let opened = try SignerPackage.decode(data).open(passphrase: passphrase)

        XCTAssertEqual(opened, original)
        XCTAssertEqual(opened.leafInfo?.commonName, "CS.test.leaf")
        XCTAssertEqual(opened.leafInfo?.organization, "Test Facility")
    }

    func testTheFileHoldsTheDocumentedFieldsAndNoPlaintext() throws {
        let original = try contents()
        let package = try SignerPackage.seal(original, passphrase: passphrase)
        let data = try package.encoded()

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["format", "salt", "iterations", "nonce", "ciphertext"])
        XCTAssertEqual(json["format"] as? String, SignerPackage.formatIdentifier)
        XCTAssertGreaterThanOrEqual(json["iterations"] as? Int ?? 0, 600_000)
        XCTAssertEqual(package.salt.count, 16)
        XCTAssertEqual(package.nonce.count, 12)

        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("PRIVATE KEY"))
        XCTAssertFalse(text.contains("CERTIFICATE"))
        // Nor a recognisable piece of the key's own base64 body.
        let keyLine = try XCTUnwrap(original.leafKey.split(separator: "\n").dropFirst().first)
        XCTAssertFalse(text.contains(keyLine))
    }

    func testTwoSealsOfTheSameSignerDiffer() throws {
        let original = try contents()
        let a = try SignerPackage.seal(original, passphrase: passphrase)
        let b = try SignerPackage.seal(original, passphrase: passphrase)
        XCTAssertNotEqual(a.salt, b.salt)
        XCTAssertNotEqual(a.nonce, b.nonce)
        XCTAssertNotEqual(a.ciphertext, b.ciphertext)
    }

    func testTheSamePassphraseInEitherUnicodeFormOpensTheFile() throws {
        let decomposed = "re\u{0301}gie de la salle 4"   // e + combining acute
        let precomposed = "r\u{00E9}gie de la salle 4"
        XCTAssertNotEqual(Array(decomposed.utf8), Array(precomposed.utf8))
        let package = try SignerPackage.seal(try contents(), passphrase: decomposed)
        XCTAssertNoThrow(try package.open(passphrase: precomposed))
    }

    // MARK: Refusals

    func testAWrongPassphraseIsRefused() throws {
        let package = try SignerPackage.seal(try contents(), passphrase: passphrase)
        XCTAssertThrowsError(try package.open(passphrase: "correct horse battery stapler")) { error in
            XCTAssertEqual(error as? SignerPackage.PackageError, .wrongPassphraseOrDamaged)
        }
    }

    func testAlteredCiphertextIsRefused() throws {
        var package = try SignerPackage.seal(try contents(), passphrase: passphrase)
        package.ciphertext[package.ciphertext.startIndex + 40] ^= 0x01
        XCTAssertThrowsError(try package.open(passphrase: passphrase)) { error in
            XCTAssertEqual(error as? SignerPackage.PackageError, .wrongPassphraseOrDamaged)
        }
    }

    func testAlteredTagNonceOrSaltIsRefused() throws {
        let sealed = try SignerPackage.seal(try contents(), passphrase: passphrase)
        var tag = sealed
        tag.ciphertext[tag.ciphertext.endIndex - 1] ^= 0x80
        var nonce = sealed
        nonce.nonce[nonce.nonce.startIndex] ^= 0x01
        var salt = sealed
        salt.salt[salt.salt.startIndex] ^= 0x01
        for package in [tag, nonce, salt] {
            XCTAssertThrowsError(try package.open(passphrase: passphrase)) { error in
                XCTAssertEqual(error as? SignerPackage.PackageError, .wrongPassphraseOrDamaged)
            }
        }
    }

    func testAnIterationCountBelowTheFloorIsRefusedBeforeDeriving() throws {
        var package = try SignerPackage.seal(try contents(), passphrase: passphrase)
        package.iterations = 1_000
        XCTAssertThrowsError(try SignerPackage.decode(package.encoded())) { error in
            XCTAssertEqual(error as? SignerPackage.PackageError, .notASignerPackage)
        }
    }

    func testAnotherFileOrANewerFormatIsRefused() throws {
        XCTAssertThrowsError(try SignerPackage.decode(Data("{\"hello\":1}".utf8))) { error in
            XCTAssertEqual(error as? SignerPackage.PackageError, .notASignerPackage)
        }
        var newer = try SignerPackage.seal(try contents(), passphrase: passphrase)
        newer.format = "alphadcp-signer-2"
        XCTAssertThrowsError(try SignerPackage.decode(newer.encoded())) { error in
            XCTAssertEqual(error as? SignerPackage.PackageError, .newerFormat)
        }
    }

    func testAShortPassphraseIsRefused() throws {
        XCTAssertThrowsError(try SignerPackage.seal(try contents(), passphrase: "eleven char")) { error in
            XCTAssertEqual(error as? SignerPackage.PackageError, .passphraseTooShort(minimum: 12))
        }
        XCTAssertNoThrow(try SignerPackage.checkPassphrase("twelve chars"))
    }

    func testASignerWithoutItsKeyCannotBeRead() throws {
        let dir = try makeSignerDirectory()
        try fm.removeItem(at: dir.appendingPathComponent("leaf.key"))
        XCTAssertThrowsError(try SignerPackage.Contents.read(fromSignerDirectory: dir)) { error in
            XCTAssertEqual(error as? SignerPackage.PackageError, .noPrivateKey)
        }
    }

    // MARK: A chain generated here

    /// A self-generated chain travels with its CA keys and format version,
    /// so the receiving station renews it as this one does. An imported one
    /// carries only what was imported.
    func testASelfGeneratedChainCarriesItsCAKeysAndAnImportedOneDoesNot() throws {
        let dir = work.appendingPathComponent("Generated", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, cn) in [("root", ".root.test"), ("intermediate", ".ca.test"), ("leaf", "CS.test.leaf")] {
            XCTAssertEqual(try openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes",
                                        "-keyout", "Generated/\(name).key", "-out", "Generated/\(name).pem",
                                        "-days", "30", "-subj", "/O=Test Facility/CN=\(cn)"]), 0, name)
        }
        try Data("7\n".utf8).write(to: dir.appendingPathComponent(".chain-version"))

        let generated = try SignerPackage.Contents.read(fromSignerDirectory: dir)
        XCTAssertTrue(generated.isSelfGenerated)
        XCTAssertEqual(generated.chainVersion, "7")
        let opened = try SignerPackage.decode(try SignerPackage.seal(generated, passphrase: passphrase).encoded())
            .open(passphrase: passphrase)
        XCTAssertEqual(opened, generated)
        let parent = work.appendingPathComponent("tmp", isDirectory: true)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        try opened.withTemporaryFiles(under: parent) { urls in
            XCTAssertEqual(Set(urls.map(\.lastPathComponent)),
                           ["leaf.key", "leaf.pem", "intermediate.pem", "root.pem",
                            "root.key", "intermediate.key", ".chain-version"])
            for url in urls { XCTAssertEqual(try permissions(url), 0o600, url.lastPathComponent) }
        }

        try Data("1".utf8).write(to: dir.appendingPathComponent(".imported"))
        let imported = try SignerPackage.Contents.read(fromSignerDirectory: dir)
        XCTAssertFalse(imported.isSelfGenerated)
        XCTAssertNil(imported.rootKey)
        XCTAssertNil(imported.intermediateKey)
    }

    func testAnEncryptedCAKeyIsRefused() throws {
        var generated = try contents()
        generated.rootKey = "-----BEGIN ENCRYPTED PRIVATE KEY-----\n"
        generated.intermediateKey = generated.leafKey
        generated.root = generated.root ?? generated.leaf
        XCTAssertThrowsError(try generated.validate()) {
            XCTAssertEqual($0 as? SignerPackage.PackageError, .noPrivateKey)
        }
    }

    // MARK: The temporary files

    func testTheTemporaryFilesArePrivateAndGoneAfterwards() throws {
        let original = try contents()
        let parent = work.appendingPathComponent("tmp", isDirectory: true)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)

        var seen: [URL] = []
        try original.withTemporaryFiles(under: parent) { urls in
            seen = urls
            XCTAssertEqual(Set(urls.map(\.lastPathComponent)),
                           ["leaf.key", "leaf.pem", "intermediate.pem", "root.pem"])
            let dir = try XCTUnwrap(urls.first?.deletingLastPathComponent())
            XCTAssertEqual(try permissions(dir), 0o700)
            for url in urls {
                XCTAssertEqual(try permissions(url), 0o600, url.lastPathComponent)
            }
            let key = try XCTUnwrap(urls.first { $0.lastPathComponent == "leaf.key" })
            XCTAssertEqual(try String(contentsOf: key, encoding: .utf8), original.leafKey)
        }

        XCTAssertFalse(seen.isEmpty)
        for url in seen { XCTAssertFalse(fm.fileExists(atPath: url.path)) }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: parent.path), [])
    }

    func testTheTemporaryFilesAreRemovedWhenTheInstallFails() throws {
        struct Refused: Error {}
        let parent = work.appendingPathComponent("tmp", isDirectory: true)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        XCTAssertThrowsError(try contents().withTemporaryFiles(under: parent) { _ in throw Refused() })
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: parent.path), [])
    }

    private func permissions(_ url: URL) throws -> Int {
        try (fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    // MARK: Naming and where it may go

    func testTheFileIsNamedAfterTheOrganization() {
        XCTAssertEqual(SignerPackage.suggestedFileName(organization: "Test Facility"),
                       "Test Facility-signer.alphadcpsigner")
        XCTAssertEqual(SignerPackage.suggestedFileName(organization: "Lab: A/B"),
                       "Lab- A-B-signer.alphadcpsigner")
        XCTAssertEqual(SignerPackage.suggestedFileName(organization: nil), "Signer-signer.alphadcpsigner")
        XCTAssertEqual(SignerPackage.suggestedFileName(organization: "..hidden"),
                       "hidden-signer.alphadcpsigner")
    }

    func testTheFileMayNotGoIntoAFolderThatIsCopiedElsewhere() throws {
        let library = work.appendingPathComponent("Library", isDirectory: true)
        let shared = work.appendingPathComponent("Shared", isDirectory: true)
        let stick = work.appendingPathComponent("Stick", isDirectory: true)
        for dir in [library, shared, stick] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let excluded = [library, shared]

        XCTAssertTrue(SignerPackage.isAllowedDestination(stick.appendingPathComponent("x.alphadcpsigner"),
                                                          excluding: excluded))
        XCTAssertFalse(SignerPackage.isAllowedDestination(library.appendingPathComponent("x.alphadcpsigner"),
                                                           excluding: excluded))
        XCTAssertFalse(SignerPackage.isAllowedDestination(
            shared.appendingPathComponent("Sites/x.alphadcpsigner"), excluding: excluded))
        // A folder whose name merely starts the same is a different folder.
        XCTAssertTrue(SignerPackage.isAllowedDestination(
            work.appendingPathComponent("Shared copy/x.alphadcpsigner"), excluding: excluded))
    }
}
