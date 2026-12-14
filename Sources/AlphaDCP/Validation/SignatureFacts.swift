import Foundation
import CryptoKit
import Security
import AlphaDCPXMLDSigC
import AlphaSubCore

// MARK: - XML signatures of CPLs and PKLs, verified here
//
// ST 429-7 and ST 429-8 sign a CPL or PKL with an enveloped XML signature
// whose KeyInfo carries the signer's whole certificate chain. A server checks
// the signature, the chain and every certificate in it (ST 430-2 §6.2) before
// it ingests anything; a package that fails is refused at the booth, not at
// QC. So each signed document is verified here end to end: the reference
// digest over the canonical document, the SignatureValue over the canonical
// SignedInfo, and the chain.

extension PackageContext {

    public struct SignatureFact: Sendable {
        public enum Document: String, Sendable { case cpl = "CPL", pkl = "PKL" }

        public struct Reference: Sendable {
            public var uri: String?
            public var digestMethod: String?
            public var transforms: [String]
            public var digestValue: String?
        }

        /// One X509Data element of KeyInfo.
        public struct KeyInfoEntry: Sendable {
            public var issuerName: String?
            public var serialNumber: String?
            public var certificate: X509Certificate?
            /// Why the certificate could not be read, when it could not.
            public var certificateError: String?
            public var hasCertificateElement: Bool
        }

        public var kind: Document
        public var relativePath: String
        public var isSMPTE: Bool
        public var cplID: UUID?
        /// The document's IssueDate: the moment its signature was made.
        public var issueDate: Date?
        /// A CPL whose track files carry a KeyId.
        public var hasEncryptedEssence: Bool = false

        public var signerPresent = false
        public var signaturePresent = false
        public var canonicalizationMethod: String?
        public var signatureMethod: String?
        public var references: [Reference] = []
        public var hasObject = false
        public var keyInfoPresent = false
        public var keyInfo: [KeyInfoEntry] = []
        public var signerIssuerName: String?
        public var signerSerial: String?
        public var signerHasIssuerSerial = false

        /// Nil when not computed (no signature, or canonicalisation failed).
        public var digestMatches: Bool?
        public var signatureVerifies: Bool?
        /// Why the signature could not be checked at all.
        public var verifyError: String?

        public var isSigned: Bool { signerPresent || signaturePresent }
        public var certificates: [X509Certificate] { keyInfo.compactMap(\.certificate) }
    }
}

extension PackageContextBuilder {

    static func extractSignatureFacts(_ ctx: PackageContext) -> [PackageContext.SignatureFact] {
        var out: [PackageContext.SignatureFact] = []
        for cpl in ctx.cpls {
            var f = SignatureVerifier.read(cpl.url, kind: .cpl, root: ctx.rootURL, isSMPTE: cpl.isSMPTE)
            f.cplID = cpl.id
            f.issueDate = cpl.issueDate.flatMap(SignatureVerifier.date)
            f.hasEncryptedEssence = cpl.trackFileAssets.contains { $0.asset.keyID != nil }
            out.append(f)
        }
        for pkl in ctx.pkls {
            var f = SignatureVerifier.read(pkl.url, kind: .pkl, root: ctx.rootURL, isSMPTE: pkl.isSMPTE)
            f.issueDate = pkl.issueDate.flatMap(SignatureVerifier.date)
            out.append(f)
        }
        return out
    }
}

enum SignatureVerifier {

    static let dsig = "http://www.w3.org/2000/09/xmldsig#"

    static func date(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s)
    }

    static func read(_ url: URL, kind: PackageContext.SignatureFact.Document,
                     root: URL, isSMPTE: Bool) -> PackageContext.SignatureFact {
        let rel = url.path.hasPrefix(root.path + "/") ? String(url.path.dropFirst(root.path.count + 1)) : url.lastPathComponent
        var fact = PackageContext.SignatureFact(kind: kind, relativePath: rel, isSMPTE: isSMPTE)
        guard let data = try? Data(contentsOf: url),
              let doc = try? UntrustedXML.document(data: data, options: [.nodePreserveWhitespace]),
              let rootElement = doc.rootElement() else { return fact }

        let signer = XMLKit.child(rootElement, "Signer")
        let signature = (rootElement.children ?? []).compactMap { $0 as? XMLElement }
            .first { $0.localName == "Signature" && $0.uri == dsig }
        fact.signerPresent = signer != nil
        fact.signaturePresent = signature != nil

        if let signer {
            let serial = XMLKit.descendants(of: signer, "X509IssuerSerial").first
            fact.signerHasIssuerSerial = serial != nil
            fact.signerIssuerName = XMLKit.text(serial, "X509IssuerName")
            fact.signerSerial = XMLKit.text(serial, "X509SerialNumber")
        }
        guard let signature else { return fact }

        let signedInfo = XMLKit.child(signature, "SignedInfo")
        fact.canonicalizationMethod = XMLKit.child(signedInfo, "CanonicalizationMethod")?.attribute(forName: "Algorithm")?.stringValue
        fact.signatureMethod = XMLKit.child(signedInfo, "SignatureMethod")?.attribute(forName: "Algorithm")?.stringValue
        fact.references = XMLKit.children(signedInfo, "Reference").map { r in
            .init(uri: r.attribute(forName: "URI")?.stringValue,
                  digestMethod: XMLKit.child(r, "DigestMethod")?.attribute(forName: "Algorithm")?.stringValue,
                  transforms: XMLKit.children(XMLKit.child(r, "Transforms"), "Transform")
                    .compactMap { $0.attribute(forName: "Algorithm")?.stringValue },
                  digestValue: XMLKit.text(r, "DigestValue"))
        }
        fact.hasObject = XMLKit.child(signature, "Object") != nil
        let keyInfo = XMLKit.child(signature, "KeyInfo")
        fact.keyInfoPresent = keyInfo != nil
        fact.keyInfo = XMLKit.children(keyInfo, "X509Data").map { x in
            let serial = XMLKit.child(x, "X509IssuerSerial")
            let certText = XMLKit.text(x, "X509Certificate")
            var entry = PackageContext.SignatureFact.KeyInfoEntry(
                issuerName: XMLKit.text(serial, "X509IssuerName"),
                serialNumber: XMLKit.text(serial, "X509SerialNumber"),
                certificate: nil, certificateError: nil,
                hasCertificateElement: XMLKit.child(x, "X509Certificate") != nil)
            if let certText {
                do { entry.certificate = try X509Certificate.fromBase64(certText) }
                catch { entry.certificateError = "\(error)" }
            }
            return entry
        }

        // The cryptography.
        var docC14N: UnsafeMutablePointer<UInt8>?
        var siC14N: UnsafeMutablePointer<UInt8>?
        var docLen = 0, siLen = 0
        var err = [CChar](repeating: 0, count: 256)
        let rc = data.withUnsafeBytes { raw in
            adcp_c14n_signature_parts(raw.baseAddress?.assumingMemoryBound(to: CChar.self), data.count,
                                      &docC14N, &docLen, &siC14N, &siLen, &err, err.count)
        }
        defer { adcp_c14n_free(docC14N); adcp_c14n_free(siC14N) }
        guard rc == 0, let docC14N, let siC14N else {
            fact.verifyError = String(cString: err)
            return fact
        }
        let canonicalDocument = Data(bytes: docC14N, count: docLen)
        let canonicalSignedInfo = Data(bytes: siC14N, count: siLen)

        if let ref = fact.references.first, let expected = ref.digestValue {
            let digest: Data
            switch ref.digestMethod {
            case "http://www.w3.org/2001/04/xmlenc#sha256":
                digest = Data(SHA256.hash(data: canonicalDocument))
            default:
                digest = Data(Insecure.SHA1.hash(data: canonicalDocument))
            }
            fact.digestMatches = digest.base64EncodedString() == expected.filter { !$0.isWhitespace }
        }

        if let sigText = XMLKit.text(signature, "SignatureValue"),
           let sigBytes = Data(base64Encoded: sigText.filter { !$0.isWhitespace }) {
            if let leaf = leafCertificate(fact), let key = leaf.secKey {
                let algorithm: SecKeyAlgorithm = fact.signatureMethod == "http://www.w3.org/2000/09/xmldsig#rsa-sha1"
                    ? .rsaSignatureMessagePKCS1v15SHA1 : .rsaSignatureMessagePKCS1v15SHA256
                fact.signatureVerifies = SecKeyVerifySignature(key, algorithm, canonicalSignedInfo as CFData,
                                                               sigBytes as CFData, nil)
            } else {
                fact.verifyError = "no certificate in KeyInfo could be identified as the signer's"
            }
        } else {
            fact.verifyError = "the SignatureValue is missing or not base64"
        }
        return fact
    }

    /// The signer: the certificate the Signer element names, else the one in
    /// the chain that issues no other.
    static func leafCertificate(_ f: PackageContext.SignatureFact) -> X509Certificate? {
        let certs = f.certificates
        if let serial = f.signerSerial,
           let named = certs.first(where: { $0.serialDecimal == serial.filter(\.isNumber) }) {
            return named
        }
        return ChainAnalysis.leaf(of: certs)
    }
}

// MARK: - Chain shape

enum ChainAnalysis {

    /// The certificate no other certificate in the set was issued by.
    static func leaf(of certs: [X509Certificate]) -> X509Certificate? {
        let leaves = certs.filter { c in !certs.contains { $0.der != c.der && $0.issuer == c.subject } }
        return leaves.count == 1 ? leaves[0] : nil
    }

    /// Leaf to root by issuer → subject, or nil when the set does not form
    /// one unbroken chain.
    static func ordered(_ certs: [X509Certificate]) -> [X509Certificate]? {
        guard var current = leaf(of: certs) else { return nil }
        var out = [current]
        while current.issuer != current.subject {
            guard let parent = certs.first(where: { $0.subject == current.issuer && $0.der != current.der }),
                  !out.contains(where: { $0.der == parent.der }) else { break }
            out.append(parent)
            current = parent
        }
        return out
    }
}

// MARK: - X509IssuerName, as written in a DCP

enum DistinguishedName {
    /// RFC 2253 text ("dnQualifier=AAAAAAAAAA\\+BBBBBBBBBBBBBBBA=,CN=.cs.x,OU=y,O=z")
    /// → attribute pairs, escapes resolved. Types are upper-cased short names.
    static func parse(_ s: String) -> [(String, String)] {
        var parts: [String] = []
        var cur = ""
        var escaped = false
        for ch in s {
            if escaped { cur.append("\\"); cur.append(ch); escaped = false; continue }
            if ch == "\\" { escaped = true; continue }
            if ch == "," || ch == ";" { parts.append(cur); cur = ""; continue }
            cur.append(ch)
        }
        parts.append(cur)
        return parts.compactMap { p in
            guard let eq = p.firstIndex(of: "=") else { return nil }
            let type = p[..<eq].trimmingCharacters(in: .whitespaces)
            var value = ""
            var esc = false
            for ch in p[p.index(after: eq)...] {
                if esc { value.append(ch); esc = false; continue }
                if ch == "\\" { esc = true; continue }
                value.append(ch)
            }
            return (canonicalType(type), value.trimmingCharacters(in: .whitespaces))
        }
    }

    static func canonicalType(_ t: String) -> String {
        switch t.uppercased() {
        case "CN", "2.5.4.3", "OID.2.5.4.3": return "CN"
        case "O", "2.5.4.10", "OID.2.5.4.10": return "O"
        case "OU", "2.5.4.11", "OID.2.5.4.11": return "OU"
        case "DNQUALIFIER", "DNQ", "2.5.4.46", "OID.2.5.4.46": return "DNQUALIFIER"
        case "C", "2.5.4.6": return "C"
        default: return t.uppercased()
        }
    }

    /// The written name names this certificate name: same attributes, any order.
    static func matches(_ written: String, _ name: X509Certificate.Name) -> Bool {
        let a = parse(written).map { "\($0.0)=\($0.1)" }.sorted()
        let b = name.attributes.map { "\(canonicalType(X509Certificate.OID.shortName($0.oid)))=\($0.value)" }.sorted()
        return a == b
    }
}
