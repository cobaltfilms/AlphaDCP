import Foundation
import CryptoKit
import CommonCrypto
import Security

// MARK: - Carrying one signer to another station
//
// DKDMs are encrypted to one leaf certificate, and the KDMs issued from them
// are signed by it. A facility with several stations sharing one key library
// therefore needs the same signer on each of them, or a DKDM received at one
// station is a file the others can list but never open. The signer is the
// facility's own — generated here or bought from a registered CA — so the app
// cannot ship it; it has to travel from the station that has it to the others.
//
// It travels as one file sealed with a passphrase: PBKDF2-SHA256 stretches the
// passphrase into an AES-256 key, and AES-GCM both hides the private key and
// proves on opening that nothing was altered. The file is meant to be carried
// on a USB stick or sent separately from the passphrase, and whoever holds
// both can sign DCPs and open DKDMs as the facility — which is why the
// passphrase has a floor and the iteration count is high enough that guessing
// one costs real time.
//
// Everything here works in memory. The plaintext — the four PEMs — is never
// written anywhere except the private temporary folder that
// `withTemporaryFiles` makes for the signer import and removes straight after.

public struct SignerPackage: Codable, Equatable, Sendable {

    /// The format this build writes and reads. A later build that changes the
    /// container writes a different identifier, which this one refuses
    /// instead of guessing at.
    public static let formatIdentifier = "alphadcp-signer-1"
    public static let fileExtension = "alphadcpsigner"
    /// Twelve characters: long enough that a passphrase is a phrase, short
    /// enough that people pick one they can type twice without writing it on
    /// the stick.
    public static let minimumPassphraseLength = 12
    /// OWASP's 2023 floor for PBKDF2-HMAC-SHA256. About half a second on a
    /// current Mac, paid once per export or import.
    public static let minimumIterations = 600_000
    /// A file asking for more than this is damaged or hostile; deriving from
    /// it would hang the import rather than fail it.
    static let maximumIterations = 20_000_000
    static let saltLength = 16

    public var format: String
    public var salt: Data
    public var iterations: Int
    public var nonce: Data
    /// The AES-GCM ciphertext with its 16-byte tag appended.
    public var ciphertext: Data

    // MARK: What is sealed

    /// The signer itself: the chain and the leaf's private key, as PEM text.
    ///
    /// The intermediate and root are optional because an imported chain may
    /// be a leaf and its root only — `DCPSigner.importChain` accepts that and
    /// so must the file that carries it.
    ///
    /// A chain this app generated also carries its two CA keys and its
    /// format version. `DCPSigner` reissues such a chain around the same keys
    /// — when the leaf has less than five years left, and whenever a
    /// certificate-format fix bumps its version — so that KDMs and DKDMs
    /// addressed to it keep working. Installed as an imported chain, the
    /// other station would do neither: it would sign with the original leaf
    /// until it expired and never receive the next fix. With the CA keys it is
    /// installed as what it is, a self-generated chain, and renews exactly as
    /// the station it came from does. A chain imported from a CA has no CA
    /// keys here to carry, and none are ever asked for.
    public struct Contents: Codable, Equatable, Sendable {
        public var root: String?
        public var intermediate: String?
        public var leaf: String
        public var leafKey: String
        /// A self-generated chain's CA keys; nil for an imported chain.
        public var rootKey: String?
        public var intermediateKey: String?
        /// A self-generated chain's `.chain-version`.
        public var chainVersion: String?

        public init(root: String?, intermediate: String?, leaf: String, leafKey: String,
                    rootKey: String? = nil, intermediateKey: String? = nil, chainVersion: String? = nil) {
            self.root = root
            self.intermediate = intermediate
            self.leaf = leaf
            self.leafKey = leafKey
            self.rootKey = rootKey
            self.intermediateKey = intermediateKey
            self.chainVersion = chainVersion
        }

        /// Whether this is a chain the app generated, carried with its CA
        /// keys, rather than one imported from a CA.
        public var isSelfGenerated: Bool {
            root != nil && intermediate != nil && rootKey != nil && intermediateKey != nil
        }

        /// The installed signer, read from its store folder (`DCPSigner`'s
        /// `root.pem`, `intermediate.pem`, `leaf.pem` and `leaf.key`, and for
        /// a self-generated chain — no `.imported` marker — `root.key`,
        /// `intermediate.key` and `.chain-version`).
        public static func read(fromSignerDirectory dir: URL) throws -> Contents {
            func text(_ name: String) -> String? {
                let url = dir.appendingPathComponent(name)
                guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
                return String(data: data, encoding: .utf8)
            }
            guard let leaf = text("leaf.pem") else { throw PackageError.noCertificate }
            guard let key = text("leaf.key") else { throw PackageError.noPrivateKey }
            var contents = Contents(root: text("root.pem"), intermediate: text("intermediate.pem"),
                                    leaf: leaf, leafKey: key)
            let imported = FileManager.default.fileExists(atPath: dir.appendingPathComponent(".imported").path)
            if !imported, let rootKey = text("root.key"), let intermediateKey = text("intermediate.key") {
                contents.rootKey = rootKey
                contents.intermediateKey = intermediateKey
                contents.chainVersion = text(".chain-version")?.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            try contents.validate()
            return contents
        }

        /// The minimum that `DCPSigner.importChain` needs, checked before
        /// anything is sealed or installed, so a broken signer is refused
        /// here with a reason rather than half-installed on the other station.
        public func validate() throws {
            guard leaf.contains("-----BEGIN CERTIFICATE-----") else { throw PackageError.noCertificate }
            for pem in [leafKey, rootKey, intermediateKey].compactMap({ $0 }) {
                if pem.contains("ENCRYPTED PRIVATE KEY") { throw PackageError.noPrivateKey }
                guard pem.contains("PRIVATE KEY-----") else { throw PackageError.noPrivateKey }
            }
            for pem in [root, intermediate].compactMap({ $0 }) {
                guard pem.contains("-----BEGIN CERTIFICATE-----") else { throw PackageError.noCertificate }
            }
        }

        /// The leaf certificate, inspected — for naming the file and for
        /// telling the operator whose signer they are about to install.
        public var leafInfo: CertificateInfo? {
            CertificateInfo.certificates(in: Data(leaf.utf8)).first.map(CertificateInfo.inspect)
        }

        /// Writes the PEMs into a fresh private folder, hands their URLs to
        /// `body`, and removes the folder whatever `body` does.
        ///
        /// The folder is created 0700 and each file 0600 at the moment it is
        /// created — not chmod-ed afterwards — so there is no instant at which
        /// another account on the Mac could read the private key. `O_EXCL`
        /// and `O_NOFOLLOW` keep a file planted at that name from being
        /// written through.
        public func withTemporaryFiles<T>(
            under parent: URL = FileManager.default.temporaryDirectory,
            _ body: ([URL]) throws -> T
        ) throws -> T {
            let dir = parent.appendingPathComponent("alphadcp-signer-\(UUID().uuidString)", isDirectory: true)
            guard mkdir(dir.path, 0o700) == 0 else {
                throw PackageError.temporaryFolder(String(cString: strerror(errno)))
            }
            defer { try? FileManager.default.removeItem(at: dir) }
            var files: [URL] = []
            var entries: [(String, String?)] = [("leaf.key", leafKey), ("leaf.pem", leaf),
                                                ("intermediate.pem", intermediate), ("root.pem", root)]
            if isSelfGenerated {
                entries += [("root.key", rootKey), ("intermediate.key", intermediateKey),
                            (".chain-version", chainVersion)]
            }
            for (name, text) in entries {
                guard let text else { continue }
                let url = dir.appendingPathComponent(name)
                try Self.writePrivately(Data(text.utf8), to: url)
                files.append(url)
            }
            return try body(files)
        }

        private static func writePrivately(_ data: Data, to url: URL) throws {
            let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw PackageError.temporaryFolder(String(cString: strerror(errno))) }
            defer { Darwin.close(fd) }
            try data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw PackageError.temporaryFolder(String(cString: strerror(errno)))
                    }
                    offset += n
                }
            }
        }
    }

    // MARK: Errors

    public enum PackageError: LocalizedError, Equatable {
        case passphraseTooShort(minimum: Int)
        case notASignerPackage
        case newerFormat
        /// AES-GCM cannot tell a wrong passphrase from an altered file — both
        /// fail the same tag check — so the message names both.
        case wrongPassphraseOrDamaged
        case noCertificate
        case noPrivateKey
        case keyDerivationFailed
        case randomnessUnavailable
        case temporaryFolder(String)

        public var errorDescription: String? {
            switch self {
            case .passphraseTooShort(let minimum):
                let minimumText = "\(minimum)"
                return String(localized: "The passphrase must be at least \(minimumText) characters long.")
            case .notASignerPackage:
                return String(localized: "That file is not an exported AlphaDCP signer.")
            case .newerFormat:
                return String(localized: "That signer file was written by a newer version of AlphaDCP. Update this station before importing it.")
            case .wrongPassphraseOrDamaged:
                return String(localized: "The passphrase is wrong, or the file has been altered. Nothing was changed.")
            case .noCertificate:
                return String(localized: "The signer has no usable certificate.")
            case .noPrivateKey:
                return String(localized: "The signer has no unencrypted private key.")
            case .keyDerivationFailed, .randomnessUnavailable:
                return String(localized: "The signer file could not be encrypted or decrypted on this Mac.")
            case .temporaryFolder(let reason):
                return String(localized: "A private temporary folder for the signer could not be written: \(reason)")
            }
        }
    }

    // MARK: Sealing

    public static func checkPassphrase(_ passphrase: String) throws {
        guard passphrase.count >= minimumPassphraseLength else {
            throw PackageError.passphraseTooShort(minimum: minimumPassphraseLength)
        }
    }

    public static func seal(_ contents: Contents, passphrase: String,
                            iterations: Int = minimumIterations) throws -> SignerPackage {
        try checkPassphrase(passphrase)
        try contents.validate()
        let rounds = max(iterations, minimumIterations)
        var salt = Data(count: saltLength)
        let status = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, saltLength, $0.baseAddress!) }
        guard status == errSecSuccess else { throw PackageError.randomnessUnavailable }

        let key = try deriveKey(passphrase: passphrase, salt: salt, iterations: rounds)
        let plaintext = try JSONEncoder().encode(contents)
        let nonce = AES.GCM.Nonce()
        let box = try AES.GCM.seal(plaintext, using: key, nonce: nonce,
                                   authenticating: Data(formatIdentifier.utf8))
        return SignerPackage(format: formatIdentifier, salt: salt, iterations: rounds,
                             nonce: Data(nonce), ciphertext: box.ciphertext + box.tag)
    }

    public func open(passphrase: String) throws -> Contents {
        try validateHeader()
        let key = try Self.deriveKey(passphrase: passphrase, salt: salt, iterations: iterations)
        let contents: Contents
        do {
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce),
                                            ciphertext: ciphertext.dropLast(16),
                                            tag: ciphertext.suffix(16))
            let plaintext = try AES.GCM.open(box, using: key,
                                             authenticating: Data(Self.formatIdentifier.utf8))
            contents = try JSONDecoder().decode(Contents.self, from: plaintext)
        } catch {
            throw PackageError.wrongPassphraseOrDamaged
        }
        try contents.validate()
        return contents
    }

    private func validateHeader() throws {
        guard format == Self.formatIdentifier else {
            throw format.hasPrefix("alphadcp-signer-") ? PackageError.newerFormat : PackageError.notASignerPackage
        }
        guard salt.count >= Self.saltLength, nonce.count == 12, ciphertext.count > 16,
              (Self.minimumIterations...Self.maximumIterations).contains(iterations)
        else { throw PackageError.notASignerPackage }
    }

    /// The passphrase is normalised to NFC first: an "é" typed on one Mac
    /// and pasted from a document on another can arrive as different code
    /// points, and the same passphrase must open the same file everywhere.
    static func deriveKey(passphrase: String, salt: Data, iterations: Int) throws -> SymmetricKey {
        let password = Array(passphrase.precomposedStringWithCanonicalMapping.utf8)
        var derived = [UInt8](repeating: 0, count: 32)
        let status = password.withUnsafeBytes { pw in
            salt.withUnsafeBytes { s in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                     pw.baseAddress?.assumingMemoryBound(to: CChar.self), pw.count,
                                     s.baseAddress?.assumingMemoryBound(to: UInt8.self), s.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                                     UInt32(iterations), &derived, derived.count)
            }
        }
        guard status == kCCSuccess else { throw PackageError.keyDerivationFailed }
        defer { _ = derived.withUnsafeMutableBytes { memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        return SymmetricKey(data: derived)
    }

    // MARK: The file

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> SignerPackage {
        let package: SignerPackage
        do { package = try JSONDecoder().decode(SignerPackage.self, from: data) }
        catch { throw PackageError.notASignerPackage }
        try package.validateHeader()
        return package
    }

    /// "<Organization>-signer.alphadcpsigner", named after the facility the
    /// leaf belongs to, so a stick holding several stations' worth of files
    /// says which is which. Characters a file name cannot hold become dashes.
    public static func suggestedFileName(organization: String?) -> String {
        let raw = (organization ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var name = String(raw.map { ch -> Character in
            ch == "/" || ch == ":" || ch == "\\" || ch.isNewline || (ch.asciiValue.map { $0 < 0x20 } ?? false) ? "-" : ch
        })
        while name.hasPrefix(".") { name.removeFirst() }
        if name.isEmpty { name = "Signer" }
        return name + "-signer." + fileExtension
    }

    /// Whether `file` may be written where it is: never inside the key
    /// library, its shared folder or the backup folder. All three are copied
    /// to other machines and services as a matter of course — the shared
    /// folder to every station, backups to a cloud — and the signer must only
    /// ever travel where the operator carried it on purpose.
    public static func isAllowedDestination(_ file: URL, excluding folders: [URL]) -> Bool {
        let target = canonicalComponents(file.deletingLastPathComponent())
        return !folders.contains { target.starts(with: canonicalComponents($0)) }
    }

    /// The path with every symlink resolved, `/var` and `/private/var`
    /// alike. Foundation's `resolvingSymlinksInPath` drops `/private` for an
    /// existing path but not for a missing one, so two spellings of one
    /// folder could compare unequal; `realpath` on the nearest existing
    /// ancestor, with the missing rest appended, cannot.
    static func canonicalComponents(_ url: URL) -> [String] {
        var existing = url.standardizedFileURL
        var rest: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path), existing.pathComponents.count > 1 {
            rest.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        var base = existing.pathComponents
        if let resolved = realpath(existing.path, nil) {
            base = URL(fileURLWithPath: String(cString: resolved)).pathComponents
            free(resolved)
        }
        return base + rest
    }
}
