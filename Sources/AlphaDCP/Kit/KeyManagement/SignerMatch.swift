import Foundation
import CryptoKit
import Security

// MARK: - Is this DKDM addressed to this station?
//
// A DKDM is encrypted to one leaf certificate. With a shared key library, a
// station lists every DKDM any station received, and the ones addressed to
// another signer cannot be opened here: offering them as an issue source
// would only fail later, at the moment the operator is issuing KDMs for a
// booking. So the library compares each DKDM's recipient with this station's
// signer leaf before it offers it.
//
// The comparison follows `DCPKDMParser`: the recipient's dnQualifier first,
// because ST 430-2 makes it base64(SHA-1(public key)) and it therefore names
// the key pair — a certificate reissued around the same key still matches.
// A recipient without one falls back to the CommonName. When neither side
// can be read the answer is "unknown", and the caller keeps the DKDM on
// offer: refusing a usable DKDM on a guess is worse than letting the parser
// give its precise reason.

/// What identifies a signer leaf to a KDM issuer.
public struct SignerIdentity: Equatable, Hashable, Sendable {
    public var commonName: String?
    public var dnQualifier: String?

    public init(commonName: String?, dnQualifier: String?) {
        self.commonName = commonName
        self.dnQualifier = dnQualifier
    }

    /// From the leaf certificate (PEM or DER). The dnQualifier is recomputed
    /// from the public key, as the parser does, rather than trusted from the
    /// subject; the subject's own value is the fallback for a key type
    /// Security cannot export.
    public init?(leafCertificate data: Data) {
        guard let cert = CertificateInfo.certificates(in: data).first else { return nil }
        let info = CertificateInfo.inspect(cert)
        var qualifier = info.dnQualifier
        if let key = SecCertificateCopyKey(cert),
           let raw = SecKeyCopyExternalRepresentation(key, nil) as Data? {
            qualifier = Data(Insecure.SHA1.hash(data: raw)).base64EncodedString()
        }
        self.init(commonName: info.commonName == "—" ? nil : info.commonName,
                  dnQualifier: qualifier)
    }

    /// The signer installed in a `DCPSigner` store folder (its `leaf.pem`).
    /// Read only: nothing is generated when there is none yet.
    public static func installed(inSignerDirectory dir: URL) -> SignerIdentity? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("leaf.pem")) else { return nil }
        return SignerIdentity(leafCertificate: data)
    }

    public enum Match: Equatable, Sendable {
        case thisSigner
        case anotherSigner
        /// Nothing comparable on one side or the other.
        case unknown
    }

    /// Compares a KDM's `X509SubjectName` (RFC 2253) with this identity.
    ///
    /// The subject is read twice, once taking an unescaped `+` as the start
    /// of another attribute (RFC 2253) and once as part of the value (how
    /// `DCPKDMParser`, splitting on commas only, reads it), and either
    /// reading matching is a match. Some issuing tools write a base64
    /// dnQualifier's `+` unescaped; the parser opens such a DKDM, and calling
    /// it "addressed to another signer" would hide a usable key source.
    public func match(recipientSubject subject: String) -> Match {
        let readings = [SubjectName(subject), SubjectName(subject, plusSeparatesAttributes: false)]
        let qualifiers = Set(readings.compactMap(\.dnQualifier))
        if let ours = dnQualifier, !qualifiers.isEmpty {
            return qualifiers.contains(ours) ? .thisSigner : .anotherSigner
        }
        let names = Set(readings.compactMap(\.commonName))
        if let ours = commonName, !names.isEmpty {
            return names.contains(ours) ? .thisSigner : .anotherSigner
        }
        return .unknown
    }
}

extension ReceivedDKDM {
    /// Whether this DKDM can be opened by `signer`. No signer installed yet
    /// is "unknown": the first signed export or DKDM import creates one.
    public func recipientMatch(_ signer: SignerIdentity?) -> SignerIdentity.Match {
        signer?.match(recipientSubject: recipientSubject) ?? .unknown
    }
}

// MARK: - Reading a subject name

/// The two attributes of an RFC 2253 subject that matter here.
///
/// RFC 2253 escapes `, + ; < > " \` and `=` with a backslash, or any byte as
/// `\XX`. A dnQualifier is base64, so about half of all real ones contain a
/// `+` and arrive as `dnQualifier=AAAAAAAA\+BBBBBBBBB\+CCCCCC\+Q=`; comparing
/// that unescaped would fail for exactly those keys. The split is therefore
/// done character by character, honouring escapes, on both `,` (between
/// RDNs) and an unescaped `+` (between the parts of a multi-valued RDN).
/// Attribute names are matched without case and also in their OID spellings,
/// since some tools write `2.5.4.46=` instead of `dnQualifier=`.
struct SubjectName: Equatable {
    var commonName: String?
    var dnQualifier: String?

    /// - Parameter plusSeparatesAttributes: false reads an unescaped `+` as
    ///   part of the value, as a parser splitting on commas only does.
    init(_ subject: String, plusSeparatesAttributes: Bool = true) {
        for component in Self.components(of: subject, splittingOnPlus: plusSeparatesAttributes) {
            guard let eq = component.firstIndex(of: "=") else { continue }
            var type = component[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            if type.hasPrefix("oid.") { type.removeFirst(4) }
            let value = String(component[component.index(after: eq)...])
                .trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty else { continue }
            switch type {
            case "cn", "commonname", "2.5.4.3": commonName = commonName ?? value
            case "dnqualifier", "2.5.4.46": dnQualifier = dnQualifier ?? value
            default: break
            }
        }
    }

    /// The `type=value` parts, with escapes resolved. An escaped `=` can only
    /// sit in a value, after the real one, so splitting each part at its
    /// first `=` stays correct.
    static func components(of subject: String, splittingOnPlus: Bool = true) -> [String] {
        var out: [String] = []
        var bytes: [UInt8] = []
        let chars = Array(subject)
        var i = 0
        func flush() {
            out.append(String(decoding: bytes, as: UTF8.self))
            bytes.removeAll()
        }
        while i < chars.count {
            let c = chars[i]
            if c == "\\", i + 1 < chars.count {
                if i + 2 < chars.count, let hi = chars[i + 1].hexDigitValue,
                   let lo = chars[i + 2].hexDigitValue {
                    bytes.append(UInt8(hi * 16 + lo))
                    i += 3
                } else {
                    bytes.append(contentsOf: Array(String(chars[i + 1]).utf8))
                    i += 2
                }
                continue
            }
            if c == "," || c == ";" || (c == "+" && splittingOnPlus) {
                flush()
            } else {
                bytes.append(contentsOf: Array(String(c).utf8))
            }
            i += 1
        }
        flush()
        return out
    }
}
