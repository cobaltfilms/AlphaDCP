import Foundation
import CryptoKit
import Security

// MARK: - A D-Cinema certificate, read field by field
//
// The Security framework verifies signatures but hides most of what ST 430-2
// constrains: how the validity dates were encoded, whether an extension is
// critical, what the AuthorityKeyIdentifier carries, whether the DER was
// minimal. So the certificate is parsed here, strictly — rule 1 of ST 430-2
// §6.2 is "reject it if it is not DER" — and Security is used only for the
// RSA arithmetic.

/// One DER TLV. `raw` is the whole encoding (tag, length and value).
struct DER {
    let tag: UInt8
    let value: ArraySlice<UInt8>
    let raw: ArraySlice<UInt8>

    enum Failure: Error, CustomStringConvertible {
        case truncated, indefiniteLength, nonMinimalLength, unexpected(String)
        var description: String {
            switch self {
            case .truncated: return "truncated"
            case .indefiniteLength: return "indefinite length (BER, not DER)"
            case .nonMinimalLength: return "length not minimally encoded (BER, not DER)"
            case .unexpected(let s): return s
            }
        }
    }

    /// Reads one element at `i`, advancing `i` past it.
    static func read(_ b: ArraySlice<UInt8>, at i: inout Int) throws -> DER {
        let start = i
        guard i < b.endIndex else { throw Failure.truncated }
        let tag = b[i]; i += 1
        guard tag & 0x1F != 0x1F else { throw Failure.unexpected("multi-byte tag") }
        guard i < b.endIndex else { throw Failure.truncated }
        var len = Int(b[i]); i += 1
        if len == 0x80 { throw Failure.indefiniteLength }
        if len > 0x80 {
            let n = len & 0x7F
            guard n <= 4, i + n <= b.endIndex else { throw Failure.truncated }
            len = 0
            for k in 0 ..< n { len = (len << 8) | Int(b[i + k]) }
            // DER: no leading zero octet, and the long form only past 127.
            if b[i] == 0 || len < 0x80 { throw Failure.nonMinimalLength }
            i += n
        }
        guard len >= 0, i + len <= b.endIndex else { throw Failure.truncated }
        let v = b[i ..< i + len]
        i += len
        return DER(tag: tag, value: v, raw: b[start ..< i])
    }

    /// The elements of a constructed value.
    func children() throws -> [DER] {
        var out: [DER] = []
        var i = value.startIndex
        while i < value.endIndex { out.append(try DER.read(value, at: &i)) }
        return out
    }

    var oid: String? {
        guard tag == 0x06, let first = value.first else { return nil }
        var parts = [Int(first) / 40, Int(first) % 40]
        var acc = 0
        for b in value.dropFirst() {
            acc = (acc << 7) | Int(b & 0x7F)
            if b & 0x80 == 0 { parts.append(acc); acc = 0 }
        }
        return parts.map(String.init).joined(separator: ".")
    }

    var string: String? {
        switch tag {
        case 0x0C: return String(decoding: value, as: UTF8.self)
        case 0x13, 0x16, 0x14: return String(decoding: value, as: UTF8.self)
        case 0x1E: // BMPString
            var u: [UInt16] = []
            var it = value.makeIterator()
            while let a = it.next(), let b = it.next() { u.append(UInt16(a) << 8 | UInt16(b)) }
            return String(decoding: u, as: UTF16.self)
        default: return nil
        }
    }

    var bool: Bool? { tag == 0x01 && value.count == 1 ? value.first != 0 : nil }

    /// An INTEGER's magnitude, leading sign octet dropped.
    var unsignedBytes: [UInt8] {
        var v = Array(value)
        while v.count > 1, v[0] == 0 { v.removeFirst() }
        return v
    }

    var int: Int? {
        guard tag == 0x02, value.count <= 8 else { return nil }
        return value.reduce(0) { ($0 << 8) | Int($1) }
    }
}

public struct X509Certificate: Sendable {

    public struct Name: Sendable, Equatable {
        /// (OID, value, DER string tag) in order.
        public var attributes: [(oid: String, value: String, tag: UInt8)]
        /// The DER of the Name, for byte comparison.
        public var der: [UInt8]

        public static func == (a: Name, b: Name) -> Bool { a.der == b.der }

        public func values(_ oid: String) -> [String] { attributes.filter { $0.oid == oid }.map(\.value) }
        public func first(_ oid: String) -> String? { values(oid).first }

        public var commonName: String? { first(OID.commonName) }
        public var organization: String? { first(OID.organization) }
        public var organizationalUnit: String? { first(OID.organizationalUnit) }
        public var dnQualifier: String? { first(OID.dnQualifier) }

        public var display: String {
            attributes.map { "\(OID.shortName($0.oid))=\($0.value)" }.joined(separator: ", ")
        }
    }

    public struct Extension: Sendable {
        public var oid: String
        public var critical: Bool
        public var value: [UInt8]
    }

    public enum TimeEncoding: Sendable { case utc, generalized }

    public var der: [UInt8]
    /// The to-be-signed body, tag and length included: what the issuer signed.
    public var tbs: [UInt8]
    public var version: Int
    public var serial: [UInt8]
    public var innerSignatureAlgorithm: String
    public var outerSignatureAlgorithm: String
    public var issuer: Name
    public var subject: Name
    public var notBefore: Date
    public var notAfter: Date
    public var notBeforeEncoding: TimeEncoding
    public var notAfterEncoding: TimeEncoding
    public var publicKeyAlgorithm: String
    /// Contents of the subjectPublicKey BIT STRING, unused-bits octet dropped.
    public var subjectPublicKey: [UInt8]
    public var rsaModulusBits: Int?
    public var rsaExponent: Int?
    public var extensions: [Extension]
    public var signature: [UInt8]

    // Decoded extensions
    public var isCA: Bool?
    public var pathLenConstraint: Int?
    public var hasBasicConstraints: Bool
    /// KeyUsage bits, bit 0 = digitalSignature … bit 6 = cRLSign.
    public var keyUsage: Set<Int>?
    public var authorityKeyID: [UInt8]?
    public var authorityCertIssuer: Name?
    public var authorityCertSerial: [UInt8]?
    public var subjectKeyID: [UInt8]?

    public enum OID {
        public static let commonName = "2.5.4.3"
        public static let country = "2.5.4.6"
        public static let organization = "2.5.4.10"
        public static let organizationalUnit = "2.5.4.11"
        public static let dnQualifier = "2.5.4.46"
        public static let sha256WithRSA = "1.2.840.113549.1.1.11"
        public static let rsaEncryption = "1.2.840.113549.1.1.1"
        public static let basicConstraints = "2.5.29.19"
        public static let keyUsage = "2.5.29.15"
        public static let authorityKeyIdentifier = "2.5.29.35"
        public static let subjectKeyIdentifier = "2.5.29.14"

        static func shortName(_ oid: String) -> String {
            switch oid {
            case commonName: return "CN"
            case country: return "C"
            case organization: return "O"
            case organizationalUnit: return "OU"
            case dnQualifier: return "dnQualifier"
            default: return oid
            }
        }
    }

    public enum ParseError: Error, CustomStringConvertible {
        case der(String)
        case structure(String)
        public var description: String {
            switch self {
            case .der(let s): return "not DER: \(s)"
            case .structure(let s): return s
            }
        }
    }

    public init(der bytes: [UInt8]) throws {
        func fail(_ s: String) -> ParseError { .structure(s) }
        do {
            let all = bytes[...]
            var i = all.startIndex
            let cert = try DER.read(all, at: &i)
            guard i == all.endIndex else { throw fail("trailing bytes after the certificate") }
            let top = try cert.children()
            guard cert.tag == 0x30, top.count == 3, top[0].tag == 0x30, top[1].tag == 0x30, top[2].tag == 0x03
            else { throw fail("not a Certificate SEQUENCE { tbsCertificate, signatureAlgorithm, signatureValue }") }
            der = bytes
            tbs = Array(top[0].raw)
            outerSignatureAlgorithm = try top[1].children().first?.oid ?? ""
            signature = Array(top[2].value.dropFirst())

            var f = try top[0].children()[...]
            // version [0] EXPLICIT INTEGER DEFAULT v1
            if let v = f.first, v.tag == 0xA0 {
                version = (try v.children().first?.int ?? 0) + 1
                f = f.dropFirst()
            } else {
                version = 1
            }
            guard f.count >= 6 else { throw fail("tbsCertificate is missing required fields") }
            let fields = Array(f)
            guard fields[0].tag == 0x02 else { throw fail("no serial number") }
            serial = Array(fields[0].value)
            innerSignatureAlgorithm = try fields[1].children().first?.oid ?? ""
            issuer = try Self.name(fields[2])
            let validity = try fields[3].children()
            guard validity.count == 2 else { throw fail("validity is not two dates") }
            (notBefore, notBeforeEncoding) = try Self.time(validity[0])
            (notAfter, notAfterEncoding) = try Self.time(validity[1])
            subject = try Self.name(fields[4])

            let spki = try fields[5].children()
            guard spki.count == 2, spki[1].tag == 0x03 else { throw fail("malformed SubjectPublicKeyInfo") }
            publicKeyAlgorithm = try spki[0].children().first?.oid ?? ""
            subjectPublicKey = Array(spki[1].value.dropFirst())
            if publicKeyAlgorithm == OID.rsaEncryption {
                var j = subjectPublicKey[...].startIndex
                let rsa = try DER.read(subjectPublicKey[...], at: &j).children()
                if rsa.count == 2 {
                    let mod = rsa[0].unsignedBytes
                    rsaModulusBits = mod.isEmpty ? 0 : (mod.count - 1) * 8 + (8 - mod[0].leadingZeroBitCount)
                    rsaExponent = rsa[1].int
                }
            }

            // extensions [3] EXPLICIT SEQUENCE OF Extension
            var exts: [Extension] = []
            if let e = fields.dropFirst(6).first(where: { $0.tag == 0xA3 }) {
                for ext in try e.children().first?.children() ?? [] {
                    let parts = try ext.children()
                    guard let oid = parts.first?.oid else { throw fail("extension without an OID") }
                    let critical = parts.count == 3 ? (parts[1].bool ?? false) : false
                    guard let octets = parts.last, octets.tag == 0x04 else { throw fail("extension \(oid) has no value") }
                    exts.append(Extension(oid: oid, critical: critical, value: Array(octets.value)))
                }
            }
            extensions = exts

            hasBasicConstraints = false
            for ext in exts {
                var k = ext.value[...].startIndex
                let v = try DER.read(ext.value[...], at: &k)
                switch ext.oid {
                case OID.basicConstraints:
                    hasBasicConstraints = true
                    let c = try v.children()
                    isCA = c.first?.bool ?? false
                    pathLenConstraint = c.first(where: { $0.tag == 0x02 })?.int
                case OID.keyUsage:
                    guard v.tag == 0x03, let unused = v.value.first else { break }
                    var bits = Set<Int>()
                    for (byteIndex, byte) in v.value.dropFirst().enumerated() {
                        for bit in 0 ..< 8 where byte & (0x80 >> bit) != 0 {
                            let n = byteIndex * 8 + bit
                            if byteIndex < v.value.count - 2 || bit < 8 - Int(unused) { bits.insert(n) }
                        }
                    }
                    keyUsage = bits
                case OID.authorityKeyIdentifier:
                    for c in try v.children() {
                        switch c.tag {
                        case 0x80: authorityKeyID = Array(c.value)
                        case 0xA1:
                            // GeneralNames → directoryName [4] EXPLICIT Name
                            if let dir = try c.children().first(where: { $0.tag == 0xA4 }),
                               let n = try dir.children().first {
                                authorityCertIssuer = try Self.name(n)
                            }
                        case 0x82: authorityCertSerial = Array(c.value)
                        default: break
                        }
                    }
                case OID.subjectKeyIdentifier:
                    subjectKeyID = Array(v.value)
                default: break
                }
            }
        } catch let e as DER.Failure {
            throw ParseError.der(e.description)
        }
    }

    static func name(_ n: DER) throws -> Name {
        var attrs: [(String, String, UInt8)] = []
        for rdn in try n.children() {
            for atv in try rdn.children() {
                let p = try atv.children()
                guard p.count == 2, let oid = p[0].oid else { continue }
                attrs.append((oid, p[1].string ?? "", p[1].tag))
            }
        }
        return Name(attributes: attrs, der: Array(n.raw))
    }

    static func time(_ t: DER) throws -> (Date, TimeEncoding) {
        let s = String(decoding: t.value, as: UTF8.self)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        switch t.tag {
        case 0x17:
            f.dateFormat = "yyMMddHHmmss'Z'"
            // X.509: two-digit years 50–99 are 19xx, 00–49 are 20xx.
            let cal = Calendar(identifier: .gregorian)
            var comps = DateComponents(); comps.year = 1950; comps.month = 1; comps.day = 1
            comps.timeZone = TimeZone(identifier: "UTC")
            f.twoDigitStartDate = cal.date(from: comps)
            guard let d = f.date(from: s) else { throw ParseError.structure("unreadable UTCTime \(s)") }
            return (d, .utc)
        case 0x18:
            f.dateFormat = "yyyyMMddHHmmss'Z'"
            guard let d = f.date(from: s) else { throw ParseError.structure("unreadable GeneralizedTime \(s)") }
            return (d, .generalized)
        default:
            throw ParseError.structure("validity date is neither UTCTime nor GeneralizedTime")
        }
    }

    // MARK: Derived values

    /// ST 430-2 §5.4: base64(SHA-1(subjectPublicKey BIT STRING contents)).
    public var publicKeyThumbprint: String {
        Data(Insecure.SHA1.hash(data: Data(subjectPublicKey))).base64EncodedString()
    }

    /// ST 430-2 §5.4: base64(SHA-1(tbsCertificate contents, tag and length excluded)).
    public var certificateThumbprint: String {
        var i = tbs[...].startIndex
        let body = (try? DER.read(tbs[...], at: &i).value).map(Array.init) ?? tbs
        return Data(Insecure.SHA1.hash(data: Data(body))).base64EncodedString()
    }

    /// The serial as a decimal string, the way X509SerialNumber is written.
    public var serialDecimal: String { Self.decimal(serial) }

    static func decimal(_ bytes: [UInt8]) -> String {
        var digits: [UInt8] = []   // little-endian base 10
        for b in bytes {
            var carry = Int(b)
            for k in 0 ..< digits.count {
                let v = Int(digits[k]) * 256 + carry
                digits[k] = UInt8(v % 10); carry = v / 10
            }
            while carry > 0 { digits.append(UInt8(carry % 10)); carry /= 10 }
        }
        return digits.isEmpty ? "0" : String(digits.reversed().map { Character(String($0)) })
    }

    var secKey: SecKey? {
        SecCertificateCreateWithData(nil, Data(der) as CFData).flatMap(SecCertificateCopyKey)
    }

    /// True when `issuer`'s key verifies this certificate's signature.
    public func isSigned(by issuer: X509Certificate) -> Bool {
        guard let key = issuer.secKey else { return false }
        return SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256,
                                     Data(tbs) as CFData, Data(signature) as CFData, nil)
    }

    // MARK: Reading text

    /// The certificates in an X509Certificate element: base64, line breaks allowed.
    public static func fromBase64(_ text: String) throws -> X509Certificate {
        let clean = text.filter { !$0.isWhitespace }
        guard let data = Data(base64Encoded: clean) else { throw ParseError.structure("X509Certificate is not base64") }
        return try X509Certificate(der: Array(data))
    }
}
