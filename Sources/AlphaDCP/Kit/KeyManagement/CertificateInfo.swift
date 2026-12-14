import Foundation
import Security
import CryptoKit

// MARK: - What a recipient certificate says about itself
//
// The address book keeps a cinema's certificates for months or years, and the
// questions asked of them then are not the ones asked on the day they arrived:
// which projector is this, has it expired, is it the same one the cinema sent
// last spring. All of that is in the certificate, so it is read once, on
// import, and kept beside the file — listing an address book must not mean
// re-parsing every certificate in it on every redraw.

public struct CertificateInfo: Codable, Equatable, Hashable, Sendable {
    /// The subject's CommonName — on a cinema device, the make, role and
    /// serial ("SM.DOREMI.IMB-123456"), which is what a projectionist reads
    /// out over the phone.
    public var commonName: String
    public var organization: String?
    /// The subject dnQualifier: ST 430-2 makes it base64(SHA-1(public key)),
    /// so it names the key pair, not the certificate around it.
    public var dnQualifier: String?
    /// base64(SHA-1(DER)) — the spelling the KDM's own DeviceList and every
    /// cinema TMS use for a certificate thumbprint.
    public var thumbprint: String
    public var notBefore: Date?
    public var notAfter: Date?
    /// Basic Constraints says CA. A KDM addressed to a CA unlocks nothing.
    public var isCertificateAuthority: Bool

    public init(commonName: String, organization: String? = nil,
                dnQualifier: String? = nil, thumbprint: String,
                notBefore: Date? = nil, notAfter: Date? = nil,
                isCertificateAuthority: Bool = false) {
        self.commonName = commonName
        self.organization = organization
        self.dnQualifier = dnQualifier
        self.thumbprint = thumbprint
        self.notBefore = notBefore
        self.notAfter = notAfter
        self.isCertificateAuthority = isCertificateAuthority
    }

    /// Short thumbprint for a table column: enough to tell two projectors
    /// apart at a glance, not enough to be mistaken for the whole value.
    public var shortThumbprint: String { String(thumbprint.prefix(10)) + "…" }

    // MARK: Expiry

    public enum Expiry: Equatable, Sendable {
        case valid
        /// Inside the warning window — the cinema should be asked for a new
        /// one before the next run, not after the booth rejects a KDM.
        case expiresSoon(days: Int)
        case expired
        case notYetValid
        /// The certificate carries no dates we could read.
        case unknown
    }

    /// How close to expiry this certificate is, at `now`. Thirty days by
    /// default: a typical run is booked a few weeks out, and a KDM cannot
    /// outlive the certificate it is addressed to.
    public func expiry(at now: Date = Date(), warningDays: Int = 30) -> Expiry {
        guard let notAfter else { return .unknown }
        if now >= notAfter { return .expired }
        if let notBefore, now < notBefore { return .notYetValid }
        let days = Int(notAfter.timeIntervalSince(now) / 86_400)
        return days < warningDays ? .expiresSoon(days: days) : .valid
    }

    // MARK: Reading

    /// Every certificate in a file: one DER certificate, or any number of PEM
    /// blocks (a chain file is leaf, intermediate and root in one).
    public static func certificates(in data: Data) -> [SecCertificate] {
        if let cert = SecCertificateCreateWithData(nil, data as CFData) {
            return [cert]
        }
        guard let text = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .isoLatin1) else { return [] }
        var out: [SecCertificate] = []
        var rest = text[...]
        while let start = rest.range(of: "-----BEGIN CERTIFICATE-----"),
              let end = rest.range(of: "-----END CERTIFICATE-----",
                                   range: start.upperBound..<rest.endIndex) {
            let body = rest[start.upperBound..<end.lowerBound]
                .components(separatedBy: .whitespacesAndNewlines).joined()
            if let der = Data(base64Encoded: body),
               let cert = SecCertificateCreateWithData(nil, der as CFData) {
                out.append(cert)
            }
            rest = rest[end.upperBound...]
        }
        return out
    }

    /// The first certificate in a file, inspected. Nil when there is none.
    public static func read(_ url: URL) -> CertificateInfo? {
        guard let data = try? Data(contentsOf: url),
              let cert = certificates(in: data).first else { return nil }
        return inspect(cert)
    }

    public static func inspect(_ cert: SecCertificate) -> CertificateInfo {
        let der = SecCertificateCopyData(cert) as Data
        let thumbprint = Data(Insecure.SHA1.hash(data: der)).base64EncodedString()

        let keys = [kSecOIDX509V1SubjectName, kSecOIDX509V1ValidityNotBefore,
                    kSecOIDX509V1ValidityNotAfter, kSecOIDBasicConstraints] as CFArray
        let values = (SecCertificateCopyValues(cert, keys, nil) as? [CFString: Any]) ?? [:]

        var commonName: String?
        var organization: String?
        var dnQualifier: String?
        if let subject = values[kSecOIDX509V1SubjectName] as? [CFString: Any],
           let entries = subject[kSecPropertyKeyValue] as? [[CFString: Any]] {
            for entry in entries {
                guard let oid = entry[kSecPropertyKeyLabel] as? String,
                      let value = entry[kSecPropertyKeyValue] as? String else { continue }
                // OIDs, not labels: Security.framework localises the labels.
                switch oid {
                case "2.5.4.3":  commonName = commonName ?? value
                case "2.5.4.10": organization = organization ?? value
                case "2.5.4.46": dnQualifier = dnQualifier ?? value
                default: break
                }
            }
        }

        func date(_ key: CFString) -> Date? {
            guard let entry = values[key] as? [CFString: Any] else { return nil }
            if let seconds = entry[kSecPropertyKeyValue] as? Double {
                return Date(timeIntervalSinceReferenceDate: seconds)
            }
            if let number = entry[kSecPropertyKeyValue] as? NSNumber {
                return Date(timeIntervalSinceReferenceDate: number.doubleValue)
            }
            return nil
        }

        return CertificateInfo(
            commonName: commonName
                ?? (SecCertificateCopySubjectSummary(cert) as String?) ?? "—",
            organization: organization,
            dnQualifier: dnQualifier,
            thumbprint: thumbprint,
            notBefore: date(kSecOIDX509V1ValidityNotBefore),
            notAfter: date(kSecOIDX509V1ValidityNotAfter),
            isCertificateAuthority: isCA(values))
    }

    /// Basic Constraints, matched on the value: the label is localised.
    private static func isCA(_ values: [CFString: Any]) -> Bool {
        guard let constraints = values[kSecOIDBasicConstraints] as? [CFString: Any],
              let entries = constraints[kSecPropertyKeyValue] as? [[CFString: Any]]
        else { return false }
        for entry in entries {
            guard let label = entry[kSecPropertyKeyLabel] as? String,
                  label.lowercased().contains("certificate authority") else { continue }
            let value = entry[kSecPropertyKeyValue]
            if let flag = value as? Bool { return flag }
            if let text = value as? String {
                return ["yes", "true", "1"].contains(text.lowercased())
            }
        }
        return false
    }

    /// A single certificate as PEM text — what the address book stores, and
    /// what the KDM generator's OpenSSL bridge reads.
    public static func pem(_ cert: SecCertificate) -> String {
        let der = SecCertificateCopyData(cert) as Data
        let b64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN CERTIFICATE-----\n\(b64)\n-----END CERTIFICATE-----\n"
    }
}
