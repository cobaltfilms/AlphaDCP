import Foundation

// MARK: - Signatures and certificates of CPLs and PKLs
//
// easyDCP: "XML files' digital signature", "Check CPL XML signature", "Check
// Certificate Chain", "Composition Signer", "Composition Signature", "Digital
// Signature of PackingList", and RDD 52's "Composition shall have valid
// signature if it contains encrypted essence". Implemented from SMPTE ST 429-7
// §6.2 and ST 429-8 §5.9–5.10 (the signature), and ST 430-2 §5 and §6.2 (the
// certificates).
//
// ST 430-2 rule 19 — the root must be in the verifier's trust list — has no
// trust list to check against here and is not reported. Rule 12 (revocation)
// likewise has no list. Rule 9 takes the document's IssueDate as the desired
// time: the chain had to be valid when the document was signed.

enum SignatureRules {
    static var all: [ValidationRule] {
        [
            SignerAndSignature(),
            EncryptedCompositionSigned(),
            Structure(),
            Digest(),
            Value(),
            SignerIdentifiesLeaf(),
            Certificates(),
            Chain(),
        ]
    }

    typealias Fact = PackageContext.SignatureFact

    static let c14n = "http://www.w3.org/TR/2001/REC-xml-c14n-20010315"
    static let rsaSHA256 = "http://www.w3.org/2001/04/xmldsig-more#rsa-sha256"
    static let rsaSHA1 = "http://www.w3.org/2000/09/xmldsig#rsa-sha1"
    static let sha1 = "http://www.w3.org/2000/09/xmldsig#sha1"
    static let enveloped = "http://www.w3.org/2000/09/xmldsig#enveloped-signature"

    static func clause(_ f: Fact) -> String {
        f.kind == .cpl ? "SMPTE ST 429-7 §6.2" : "SMPTE ST 429-8 §5.9–5.10"
    }

    static func finding(_ id: String, _ f: Fact, _ severity: Severity, _ message: String,
                        _ detail: String? = nil, clause: String? = nil) -> Finding {
        Finding(ruleID: id, clause: clause ?? Self.clause(f), severity: severity,
                message: "\(f.kind.rawValue) \(f.relativePath): \(message)", detail: detail,
                assetPath: f.relativePath, cplID: f.cplID)
    }

    /// "Composition Signer": one without the other is malformed.
    struct SignerAndSignature: ValidationRule {
        let id = "ST429-SIGNER-SIGNATURE"
        let clause = "SMPTE ST 429-7 §6.2; ST 429-8 §5.9–5.10"
        let name = "Signer and Signature appear together"
        let scope = RuleScope.package
        let severity = Severity.error
        func applies(to ctx: PackageContext) -> Bool { !ctx.signatureFacts.isEmpty }
        func check(_ ctx: PackageContext) -> [Finding] {
            ctx.signatureFacts.compactMap { f in
                if f.signerPresent && !f.signaturePresent {
                    return finding(id, f, .error, "Signer is present but there is no Signature.",
                                   "If the Signer element is present, then the Signature element shall also be present.")
                }
                if f.signaturePresent && !f.signerPresent {
                    return finding(id, f, .error, "Signature is present but there is no Signer.",
                                   "If the Signature element is present, then the Signer element shall also be present.")
                }
                return nil
            }
        }
    }

    /// An encrypted composition must be signed: a server cannot trust the
    /// KeyIds of a CPL nobody vouches for, and RDD 52 makes it explicit.
    struct EncryptedCompositionSigned: ValidationRule {
        let id = "DCI-ENCRYPTED-CPL-SIGNED"
        let clause = "DCI DCSS §5.4; SMPTE RDD 52"
        let name = "A CPL with encrypted essence is signed"
        let scope = RuleScope.cpl
        let severity = Severity.error
        func applies(to ctx: PackageContext) -> Bool { ctx.signatureFacts.contains { $0.kind == .cpl && $0.hasEncryptedEssence } }
        func check(_ ctx: PackageContext) -> [Finding] {
            ctx.signatureFacts.filter { $0.kind == .cpl && $0.hasEncryptedEssence && !$0.isSigned }.map {
                finding(id, $0, .error, "it references encrypted track files but is not signed.",
                        "A server will not play encrypted content from an unsigned composition.", clause: clause)
            }
        }
    }

    /// The constraints ST 429-7/-8 put on the XML-DSig construct.
    struct Structure: ValidationRule {
        let id = "ST429-SIGNATURE-STRUCTURE"
        let clause = "SMPTE ST 429-7 §6.2; ST 429-8 §5.10"
        let name = "XML signature structure"
        let scope = RuleScope.package
        let severity = Severity.error
        func applies(to ctx: PackageContext) -> Bool { ctx.signatureFacts.contains(where: \.signaturePresent) }
        func check(_ ctx: PackageContext) -> [Finding] {
            ctx.signatureFacts.filter(\.signaturePresent).flatMap { f -> [Finding] in
                var out: [String] = []
                if f.canonicalizationMethod != c14n {
                    out.append("CanonicalizationMethod is \(f.canonicalizationMethod ?? "missing"), not \(c14n).")
                }
                // InterOp packages predate the SHA-256 profile; RSA-SHA1 was usual there.
                let allowed = f.isSMPTE ? [rsaSHA256] : [rsaSHA256, rsaSHA1]
                if !allowed.contains(f.signatureMethod ?? "") {
                    out.append("SignatureMethod is \(f.signatureMethod ?? "missing"), not \(rsaSHA256).")
                }
                if f.references.count != 1 {
                    out.append("SignedInfo has \(f.references.count) Reference elements; the enveloped signature has exactly one.")
                }
                if let r = f.references.first {
                    if r.uri != "" { out.append("the Reference URI is \(r.uri.map { "\"\($0)\"" } ?? "absent"); it shall be \"\" (the whole document).") }
                    if r.transforms != [enveloped] {
                        out.append("the Reference shall carry exactly one Transform, \(enveloped); found \(r.transforms.isEmpty ? "none" : r.transforms.joined(separator: ", ")).")
                    }
                    if r.digestMethod != sha1 {
                        out.append("DigestMethod is \(r.digestMethod ?? "missing"), not \(sha1).")
                    }
                }
                if f.hasObject { out.append("the Signature contains an Object element, which shall not be present.") }
                if !f.keyInfoPresent {
                    out.append("there is no KeyInfo; it shall carry the signer's entire certificate chain.")
                } else {
                    if f.keyInfo.isEmpty { out.append("KeyInfo carries no X509Data.") }
                    for (i, e) in f.keyInfo.enumerated() {
                        if e.issuerName == nil || e.serialNumber == nil {
                            out.append("X509Data \(i + 1) has no complete X509IssuerSerial.")
                        }
                        if !e.hasCertificateElement { out.append("X509Data \(i + 1) has no X509Certificate.") }
                    }
                }
                if f.signerPresent && !f.signerHasIssuerSerial {
                    out.append("the Signer carries no X509IssuerSerial identifying the signing certificate.")
                }
                return out.map { finding(id, f, .error, $0) }
            }
        }
    }

    /// The reference digest: was the document changed after signing?
    struct Digest: ValidationRule {
        let id = "ST429-SIGNATURE-DIGEST"
        let clause = "SMPTE ST 429-7 §6.2; ST 429-8 §5.10; W3C XML-Signature §3.2.1"
        let name = "Signed document unchanged since signing (reference digest)"
        let scope = RuleScope.package
        let severity = Severity.error
        func applies(to ctx: PackageContext) -> Bool { ctx.signatureFacts.contains(where: \.signaturePresent) }
        func check(_ ctx: PackageContext) -> [Finding] {
            ctx.signatureFacts.filter(\.signaturePresent).compactMap { f in
                if let why = f.verifyError, f.digestMatches == nil {
                    return finding(id, f, .error, "the signature could not be verified: \(why).")
                }
                guard f.digestMatches == false else { return nil }
                return finding(id, f, .error, "the document does not match its signature's digest — it was changed after it was signed.",
                               "Any edit, even whitespace or a re-save by an editor that reformats XML, breaks the signature. Re-sign it.")
            }
        }
    }

    /// The SignatureValue, checked with the signer's public key.
    struct Value: ValidationRule {
        let id = "ST429-SIGNATURE-VALUE"
        let clause = "SMPTE ST 429-7 §6.2; ST 429-8 §5.10; W3C XML-Signature §3.2.2"
        let name = "SignatureValue verifies with the signer's certificate"
        let scope = RuleScope.package
        let severity = Severity.error
        func applies(to ctx: PackageContext) -> Bool { ctx.signatureFacts.contains(where: \.signaturePresent) }
        func check(_ ctx: PackageContext) -> [Finding] {
            ctx.signatureFacts.filter(\.signaturePresent).compactMap { f in
                if f.signatureVerifies == nil, f.digestMatches != nil, let why = f.verifyError {
                    return finding(id, f, .error, "the SignatureValue could not be checked: \(why).")
                }
                guard f.signatureVerifies == false else { return nil }
                return finding(id, f, .error, "the SignatureValue does not verify with the signer's public key.",
                               "Either SignedInfo was altered or the document was signed with a different key than the certificate it carries.")
            }
        }
    }

    /// The Signer element names the certificate that signed.
    struct SignerIdentifiesLeaf: ValidationRule {
        let id = "ST429-SIGNER-CERTIFICATE"
        let clause = "SMPTE ST 429-8 §5.9; ST 429-7 §6.2"
        let name = "Signer names the signing certificate"
        let scope = RuleScope.package
        let severity = Severity.error
        func applies(to ctx: PackageContext) -> Bool { ctx.signatureFacts.contains { $0.signerHasIssuerSerial && !$0.certificates.isEmpty } }
        func check(_ ctx: PackageContext) -> [Finding] {
            ctx.signatureFacts.filter { $0.signerHasIssuerSerial && !$0.certificates.isEmpty }.compactMap { f in
                guard let serial = f.signerSerial?.filter(\.isNumber), let issuer = f.signerIssuerName else { return nil }
                let named = f.certificates.first { $0.serialDecimal == serial && DistinguishedName.matches(issuer, $0.issuer) }
                guard let named else {
                    return finding(id, f, .error, "the Signer's X509IssuerSerial (serial \(serial)) names no certificate in KeyInfo.",
                                   "Issuer written: \(issuer).")
                }
                if let leaf = ChainAnalysis.leaf(of: f.certificates), leaf.der != named.der {
                    return finding(id, f, .error, "the Signer names \(named.subject.commonName ?? "a certificate") rather than the leaf of the chain, \(leaf.subject.commonName ?? "?").")
                }
                return nil
            }
        }
    }

    // MARK: ST 430-2 — each certificate

    struct Certificates: ValidationRule {
        let id = "ST430-2-CERTIFICATE"
        let clause = "SMPTE ST 430-2 §5, §6.2 rules 1–15"
        let name = "Signer certificates conform to ST 430-2"
        let scope = RuleScope.package
        let severity = Severity.error
        func applies(to ctx: PackageContext) -> Bool { ctx.signatureFacts.contains { !$0.keyInfo.isEmpty } }

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []
            // The same chain signs the CPL and the PKL: report each defect of
            // each certificate once, naming every document it signs.
            var seen: [String: Int] = [:]
            for f in ctx.signatureFacts where !f.keyInfo.isEmpty {
                let certs = f.certificates
                for (i, entry) in f.keyInfo.enumerated() {
                    if let err = entry.certificateError {
                        out.append(finding("\(id)-DER", f, .error, "certificate \(i + 1) in KeyInfo cannot be read: \(err).",
                                           "ST 430-2 §6.2 rule 1: reject a certificate that is not DER.", clause: "SMPTE ST 430-2 §6.2 rule 1"))
                        continue
                    }
                    guard let c = entry.certificate else { continue }
                    for issue in SignatureRules.certificateIssues(c, in: certs) {
                        let key = "\(c.certificateThumbprint)|\(issue.key)"
                        if let at = seen[key] {
                            let prev = out[at]
                            out[at] = Finding(ruleID: prev.ruleID, clause: prev.clause, severity: prev.severity,
                                              message: prev.message, detail: (prev.detail ?? "") + " Also in \(f.kind.rawValue) \(f.relativePath).",
                                              assetPath: prev.assetPath, cplID: prev.cplID)
                            continue
                        }
                        seen[key] = out.count
                        out.append(Finding(ruleID: "\(id)-\(issue.key)", clause: issue.clause, severity: issue.severity,
                                           message: "\(f.kind.rawValue) \(f.relativePath): certificate \"\(c.subject.commonName ?? "?")\" \(issue.message)",
                                           detail: issue.detail, assetPath: f.relativePath, cplID: f.cplID))
                    }
                }
            }
            return out
        }
    }

    struct CertIssue {
        var key: String
        var severity: Severity = .error
        var message: String
        var detail: String?
        var clause: String
    }

    static let knownExtensions: Set<String> = [
        X509Certificate.OID.basicConstraints, X509Certificate.OID.keyUsage,
        X509Certificate.OID.authorityKeyIdentifier, X509Certificate.OID.subjectKeyIdentifier,
    ]

    static func certificateIssues(_ c: X509Certificate, in chain: [X509Certificate]) -> [CertIssue] {
        var out: [CertIssue] = []
        func add(_ key: String, _ rule: String, _ message: String, _ detail: String? = nil, _ sev: Severity = .error) {
            out.append(CertIssue(key: key, severity: sev, message: message, detail: detail, clause: "SMPTE ST 430-2 \(rule)"))
        }
        // 2
        if c.version != 3 { add("VERSION", "§6.2 rule 2", "is X.509 version \(c.version), not version 3.") }
        // 3
        for e in c.extensions where e.critical && !knownExtensions.contains(e.oid) {
            add("CRITICAL-EXTENSION", "§6.2 rule 3", "marks an unrecognised extension (\(e.oid)) critical.")
        }
        // 4: required fields
        if !c.hasBasicConstraints { add("BASIC-CONSTRAINTS", "§5.2, §6.2 rule 4", "has no BasicConstraints extension.") }
        if c.keyUsage == nil { add("KEY-USAGE", "§5.2, §6.2 rules 4 and 6", "has no KeyUsage extension.") }
        if c.authorityKeyID == nil && c.authorityCertIssuer == nil {
            add("AUTHORITY-KEY-ID", "§5.2, §6.2 rules 4 and 14", "has no AuthorityKeyIdentifier.")
        } else if c.authorityCertIssuer == nil || c.authorityCertSerial == nil {
            add("AUTHORITY-KEY-ID", "§5.2 Table 2", "has an AuthorityKeyIdentifier without AuthorityCertIssuer and AuthorityCertSerialNumber.",
                "Some servers look the issuer up by these two fields and reject the chain when they are missing.")
        }
        // Naming (§5.3): exactly one of each attribute, no CountryName.
        for (name, label) in [(c.subject, "subject"), (c.issuer, "issuer")] {
            for (oid, attr) in [(X509Certificate.OID.organization, "OrganizationName"),
                                (X509Certificate.OID.organizationalUnit, "OrganizationUnitName"),
                                (X509Certificate.OID.commonName, "CommonName"),
                                (X509Certificate.OID.dnQualifier, "dnQualifier")] where name.values(oid).count != 1 {
                add("NAME-\(attr.uppercased())", "§5.3", "has \(name.values(oid).count) \(attr) attributes in its \(label) name; exactly one is required.")
            }
            if !name.values(X509Certificate.OID.country).isEmpty {
                add("NAME-COUNTRY", "§5.3 Table 3", "carries a CountryName in its \(label) name, which shall not appear.")
            }
        }
        // 5, 6
        let ca = c.isCA ?? false
        if ca {
            if c.pathLenConstraint == nil || (c.pathLenConstraint ?? 0) < 0 {
                add("PATH-LENGTH", "§6.2 rule 5", "is a CA without a PathLenConstraint; chains of unbounded length are disallowed.")
            }
            if let ku = c.keyUsage, !ku.contains(5) || !ku.isSubset(of: [5, 6]) {
                add("KEY-USAGE", "§6.2 rule 6", "is a CA whose KeyUsage is \(usage(ku)); only keyCertSign (and optionally cRLSign) may be set.")
            }
        } else {
            if let p = c.pathLenConstraint, p != 0 {
                add("PATH-LENGTH", "§6.2 rule 5", "is not a CA but has a PathLenConstraint of \(p).")
            }
            if let ku = c.keyUsage, ku.contains(5) || ku.contains(6) || ku.isDisjoint(with: [0, 2]) {
                add("KEY-USAGE", "§6.2 rule 6", "is a leaf whose KeyUsage is \(usage(ku)); digitalSignature and/or keyEncipherment shall be set, keyCertSign and cRLSign shall not.")
            }
        }
        // 7
        if c.subject.organization != c.issuer.organization {
            add("ORGANIZATION", "§6.2 rule 7", "has subject OrganizationName \"\(c.subject.organization ?? "")\" but issuer OrganizationName \"\(c.issuer.organization ?? "")\".")
        }
        // 8
        if !ca, let cn = c.subject.commonName {
            let roles = cn.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            if roles.isEmpty || cn.hasPrefix(".") {
                add("ROLE", "§5.3.4, §6.2 rule 8", "is a leaf with no role in its CommonName \"\(cn)\".",
                    "At least one role (for example CS, content signer) shall precede the first period.")
            }
        } else if ca, let cn = c.subject.commonName, !cn.contains(".") {
            add("ROLE", "§5.3.4", "has no period in its CommonName \"\(cn)\"; a CA without roles starts it with one.")
        }
        // 10
        if c.innerSignatureAlgorithm != X509Certificate.OID.sha256WithRSA || c.outerSignatureAlgorithm != X509Certificate.OID.sha256WithRSA {
            add("SIGNATURE-ALGORITHM", "§5.2, §6.2 rule 10", "is signed with \(c.outerSignatureAlgorithm) (body says \(c.innerSignatureAlgorithm)); both shall be sha256WithRSAEncryption.")
        }
        // 11
        if c.publicKeyAlgorithm != X509Certificate.OID.rsaEncryption || c.rsaModulusBits != 2048 || c.rsaExponent != 65537 {
            add("PUBLIC-KEY", "§5.2, §6.2 rule 11", "has a \(c.publicKeyAlgorithm == X509Certificate.OID.rsaEncryption ? "\(c.rsaModulusBits ?? 0)-bit RSA key with exponent \(c.rsaExponent ?? 0)" : "non-RSA key"); a 2048-bit RSA key with exponent 65537 is required.")
        }
        // Serial (§5.2): unsigned, at most 64 bits.
        if c.serial.first.map({ $0 & 0x80 != 0 }) == true || c.serial.drop(while: { $0 == 0 }).count > 8 {
            add("SERIAL", "§5.2 Table 2", "has a serial number that is negative or longer than 64 bits.", nil, .warning)
        }
        // Validity encoding (§5.2): UTCTime through 2049, GeneralizedTime from 2050.
        for (date, enc, label) in [(c.notBefore, c.notBeforeEncoding, "notBefore"), (c.notAfter, c.notAfterEncoding, "notAfter")] {
            let year = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC")!, from: date).year ?? 0
            if (year < 2050) != (enc == .utc) {
                add("VALIDITY-ENCODING", "§5.2 Table 2", "encodes its \(label) date (\(year)) as \(enc == .utc ? "UTCTime" : "GeneralizedTime"); dates through 2049 shall be UTCTime, later ones GeneralizedTime.", nil, .warning)
            }
        }
        // Not a rule of ST 430-2, which sets no ceiling: a validity reaching
        // past 2038-01-19T03:14:07Z overflows a signed 32-bit time_t. Barco
        // ICMPs are reported to reject such a CPL signature, ClairMeta warns,
        // and easyDCP's own chain stops in December 2037.
        if c.notAfter > Date(timeIntervalSince1970: 2_147_483_647) {
            add("TIME-2038", "(no rule; 32-bit time_t limit)", "is valid until \(SignatureRules.Chain.day(c.notAfter)), past 19 January 2038: servers that keep time in 32 bits can read that as already expired and refuse the signature (reported on Barco ICMPs). End the chain in 2037 or earlier.", nil, .warning)
        }
        // 13
        if let dnq = c.subject.dnQualifier, dnq != c.publicKeyThumbprint {
            add("DNQUALIFIER", "§5.3.1, §6.2 rule 13", "has subject dnQualifier \(dnq), which is not the thumbprint of its public key (\(c.publicKeyThumbprint)).")
        }
        // 14, 15: find the issuer in the chain and check its signature.
        let issuer = chain.first { $0.subject == c.issuer }
        if let issuer {
            if let dnq = c.issuer.dnQualifier, dnq != issuer.publicKeyThumbprint {
                add("ISSUER-DNQUALIFIER", "§5.3.1", "names an issuer dnQualifier \(dnq) that is not the thumbprint of its issuer's key.")
            }
            if let serial = c.authorityCertSerial {
                // AuthorityCertIssuer/SerialNumber name the issuer's own certificate.
                if serial.drop(while: { $0 == 0 }) != issuer.serial.drop(while: { $0 == 0 }) ||
                    (c.authorityCertIssuer.map { $0 != issuer.issuer } ?? false) {
                    add("AUTHORITY-KEY-ID", "§6.2 rule 14", "has an AuthorityKeyIdentifier that does not identify its issuer's certificate.",
                        "AuthorityCertIssuer and AuthorityCertSerialNumber shall be the issuer certificate's own issuer and serial.")
                }
            }
            if !c.isSigned(by: issuer) {
                add("SIGNATURE", "§6.2 rule 15", "has a signature that its issuer's public key does not verify.")
            }
        } else {
            add("ISSUER-MISSING", "§6.2 rule 14", "was issued by \"\(c.issuer.commonName ?? c.issuer.display)\", which is not in the chain.")
        }
        return out
    }

    static func usage(_ bits: Set<Int>) -> String {
        let names = ["digitalSignature", "nonRepudiation", "keyEncipherment", "dataEncipherment",
                     "keyAgreement", "keyCertSign", "cRLSign", "encipherOnly", "decipherOnly"]
        let s = bits.sorted().map { $0 < names.count ? names[$0] : "bit \($0)" }
        return s.isEmpty ? "empty" : s.joined(separator: ", ")
    }

    // MARK: ST 430-2 — the chain

    struct Chain: ValidationRule {
        let id = "ST430-2-CHAIN"
        let clause = "SMPTE ST 430-2 §6.2 rules 9, 16–18; ST 429-8 §5.10"
        let name = "Signer certificate chain is complete, ordered and nested"
        let scope = RuleScope.package
        let severity = Severity.error
        func applies(to ctx: PackageContext) -> Bool { ctx.signatureFacts.contains { !$0.certificates.isEmpty } }

        func check(_ ctx: PackageContext) -> [Finding] {
            ctx.signatureFacts.filter { !$0.certificates.isEmpty }.flatMap { f -> [Finding] in
                var out: [Finding] = []
                func add(_ key: String, _ sev: Severity, _ msg: String, _ detail: String? = nil, _ clause: String) {
                    out.append(Finding(ruleID: "\(id)-\(key)", clause: clause, severity: sev,
                                       message: "\(f.kind.rawValue) \(f.relativePath): \(msg)", detail: detail,
                                       assetPath: f.relativePath, cplID: f.cplID))
                }
                let certs = f.certificates
                guard let ordered = ChainAnalysis.ordered(certs) else {
                    let leaves = certs.filter { c in !certs.contains { $0.der != c.der && $0.issuer == c.subject } }
                    add("LEAF", .error, leaves.isEmpty ? "no certificate in KeyInfo is a leaf; the chain loops."
                                                       : "KeyInfo holds \(leaves.count) leaf certificates; one chain has one.",
                        "A certificate chain shall be complete and not contain any unassociated certificates.",
                        "SMPTE ST 429-8 §5.10; ST 430-2 §6.2")
                    return out
                }
                if ordered.count < certs.count {
                    add("UNASSOCIATED", .error, "KeyInfo holds \(certs.count - ordered.count) certificate(s) that are not part of the signer's chain.",
                        "A certificate chain shall be complete and not contain any unassociated certificates.", "SMPTE ST 429-8 §5.10")
                }
                if let root = ordered.last, root.issuer != root.subject {
                    add("INCOMPLETE", .error, "the chain stops at \"\(root.subject.commonName ?? "?")\", whose issuer \"\(root.issuer.commonName ?? "?")\" is not included.",
                        "KeyInfo shall contain the entire certificate chain for the signer.", "SMPTE ST 429-8 §5.10")
                }
                // Order: leaf first, root last — what servers and easyDCP expect.
                let keyInfoOrder = certs.map(\.der)
                if keyInfoOrder != ordered.map(\.der) && keyInfoOrder != ordered.reversed().map(\.der) {
                    add("ORDER", .warning, "the certificates in KeyInfo are not in chain order.",
                        "List them leaf to root (or root to leaf); some servers walk KeyInfo in order.", "SMPTE ST 429-8 §5.10")
                } else if keyInfoOrder.count > 1, keyInfoOrder == ordered.reversed().map(\.der) {
                    add("ORDER", .warning, "KeyInfo lists the root first; the root is expected last.",
                        "A possible root certificate was found at a position which is not the last in the chain.", "SMPTE ST 429-8 §5.10")
                }
                // 16
                if ordered.count < 3 {
                    add("LENGTH", .warning, "the chain has \(ordered.count) certificate(s); three are recommended.",
                        nil, "SMPTE ST 430-2 §6.2 rule 16")
                }
                // 17, 18
                for (child, parent) in zip(ordered, ordered.dropFirst()) {
                    if child.issuer != parent.subject {
                        add("ISSUER-NAME", .error, "\"\(child.subject.commonName ?? "?")\" names an issuer that is not its parent's subject.",
                            nil, "SMPTE ST 430-2 §6.2 rule 17")
                    }
                    if child.notBefore < parent.notBefore || child.notAfter > parent.notAfter {
                        add("NESTING", .error, "\"\(child.subject.commonName ?? "?")\" is valid \(Self.day(child.notBefore))–\(Self.day(child.notAfter)), outside its issuer's \(Self.day(parent.notBefore))–\(Self.day(parent.notAfter)).",
                            "A child's validity shall lie within its issuer's: some servers reject the whole chain.", "SMPTE ST 430-2 §6.2 rule 18")
                    }
                }
                // 9, at the moment of signing.
                if let signed = f.issueDate {
                    for c in ordered where signed < c.notBefore || signed > c.notAfter {
                        add("VALID-AT-SIGNING", .error, "\"\(c.subject.commonName ?? "?")\" was not valid on the document's IssueDate (\(Self.day(signed))): it is valid \(Self.day(c.notBefore))–\(Self.day(c.notAfter)).",
                            nil, "SMPTE ST 430-2 §6.2 rule 9")
                    }
                }
                // Expired now: the signature was fine when made, but servers check today's date.
                let now = Date()
                for c in ordered where now > c.notAfter {
                    add("EXPIRED", .warning, "\"\(c.subject.commonName ?? "?")\" expired on \(Self.day(c.notAfter)).",
                        "Servers that check validity against today's date will refuse the package; re-sign it with a current chain.",
                        "SMPTE ST 430-2 §6.2 rule 9")
                }
                return out
            }
        }

        static func day(_ d: Date) -> String {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(identifier: "UTC")
            f.dateFormat = "yyyy-MM-dd"
            return f.string(from: d)
        }
    }
}
