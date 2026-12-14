import Foundation
import AlphaSubDCPWrite

// MARK: - Who a package says it comes from
//
// A CPL, a PKL and an ASSETMAP each carry an <Issuer>: the organisation that
// made the package, as opposed to <Creator>, the tool it was made with. There
// is no field for it in the app, so it was a constant — and the constant was
// "AlphaSub", the name of the other product, which a lab reading a QC report
// takes for the name of whoever delivered the film.
//
// The organisation is already known: it is the one the signing certificate
// was made out to, set once per facility in the signer sheet. A package now
// says that name. An imported composition keeps the issuer it arrived with.

public enum DCPIssuerName {

    /// What the app wrote before it had a name to give. A composition that
    /// still carries it — every project saved by 1.4.3 and earlier does — has
    /// no issuer of its own.
    public static let placeholder = "AlphaSub"

    /// What a package made with no organisation set anywhere says.
    public static let fallback = "AlphaDCP"

    /// The issuer a package is written with: the composition's own when it
    /// has one, the signing certificate's organisation otherwise.
    public static func resolve(_ stored: String,
                               organization: String? = signerOrganization()) -> String {
        let own = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        if !own.isEmpty, own != placeholder { return own }
        return name(forOrganization: organization)
    }

    /// The organisation as an issuer. A signer never given a name carries the
    /// same placeholder in its certificate, and says nothing either.
    public static func name(forOrganization organization: String?) -> String {
        let org = (organization ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return org.isEmpty || org == placeholder ? fallback : org
    }

    /// The organisation of the installed signing certificate — read from the
    /// certificate itself, so an imported chain answers with its own O=. When
    /// no certificate has been made yet, the name the next one will be made
    /// out to. Never generates a chain: planning an export must not.
    public static func signerOrganization() -> String? {
        let leaf = DCPSigner.storeDirectory.appendingPathComponent("leaf.pem")
        if let organization = CertificateInfo.read(leaf)?.organization,
           !organization.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return organization
        }
        return DCPSigner.organization
    }
}
