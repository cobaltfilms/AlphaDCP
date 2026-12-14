import Foundation

// MARK: - Cinema or lab, from the certificate alone
//
// A CERTS folder from a distributor holds both kinds of recipient side by
// side: the projectors of the cinemas it books, and the mastering systems of
// the labs it sends DKDMs to. Filing a lab's Clipster under Cinemas is not
// harmless — it is then offered as a KDM recipient, and a KDM for a mastering
// station is a key nobody can use at a booth. The certificate usually says
// which it is.
//
// ST 430-2 device certificates name the device's roles in the subject
// CommonName, before the first dot: "SM PR.Barco-ICMP.0000000001" is a
// security manager and projector, "CS.gridlab…" a content signer. A content
// signer is what a KDM-issuing system identifies itself with, so it is a lab
// or distributor; SM, MD, PR and the other booth roles are playback. Not every
// manufacturer fills the roles in, so the make or product in the CN or the
// Organization is the second clue.
//
// A verdict is a proposal. It decides where a NEW site lands, and what the
// "Classify Automatically" command suggests; it never moves a site the user
// filed by hand on its own.

public enum CertificateClassifier {

    public struct Verdict: Equatable, Sendable {
        public var kind: KeySite.Kind
        /// Why, in a few words, for the "Classified automatically: …" tooltip.
        public var reason: String

        public init(kind: KeySite.Kind, reason: String) {
            self.kind = kind
            self.reason = reason
        }
    }

    /// ST 430-2 roles a playback device's certificate carries: security
    /// manager, media decryptor (and its audio, image and subtitle variants),
    /// projector, link encryptor and decryptor, forensic marker, secure
    /// processing block, object-based audio.
    static let playbackRoles: Set<String> = [
        "SM", "SMS", "MD", "MDA", "MDI", "MDS", "PR", "LE", "LD", "FM", "SPB", "OBAE",
    ]

    /// A name to look for, and whether it must stand as a whole word. Short
    /// names are whole words, or "NEC" would match inside an unrelated
    /// serial; distinctive names match anywhere, because manufacturers glue
    /// them to model numbers ("Barco-ICMP", "DCP2000-240001").
    struct Marker: Sendable {
        var needle: String
        var display: String
        var wholeWord: Bool
    }

    /// Mastering and KDM-issuing systems: their certificates belong to labs
    /// and distributors, even when they also carry a playback role (a
    /// Clipster plays back what it masters and says MDA MDI SM). Kept in one
    /// list so adding a product is one line.
    static let issuingSystems: [Marker] = [
        Marker(needle: "clipster", display: "Clipster", wholeWord: false),
        Marker(needle: "easydcp", display: "easyDCP", wholeWord: false),
        Marker(needle: "fraunhofer", display: "Fraunhofer", wholeWord: false),
        Marker(needle: "dcp o matic", display: "DCP-o-matic", wholeWord: false),
        Marker(needle: "dcpomatic", display: "DCP-o-matic", wholeWord: false),
        Marker(needle: "cineasset", display: "CineAsset", wholeWord: false),
        Marker(needle: "qube master", display: "Qube Master", wholeWord: false),
        Marker(needle: "qubemaster", display: "Qube Master", wholeWord: false),
        Marker(needle: "qubewire", display: "QubeWire", wholeWord: false),
        Marker(needle: "qube wire", display: "QubeWire", wholeWord: false),
        Marker(needle: "kdomain", display: "KDM domain", wholeWord: false),
        Marker(needle: "kdm", display: "KDM", wholeWord: true),
        Marker(needle: "dolby cinema asset", display: "Dolby Cinema Asset Manager", wholeWord: false),
        Marker(needle: "dcam", display: "DCAM", wholeWord: true),
    ]

    /// Cinema playback makes and products: servers, media blocks, projectors.
    static let playbackMakes: [Marker] = [
        Marker(needle: "barco", display: "Barco", wholeWord: false),
        Marker(needle: "icmp", display: "ICMP", wholeWord: true),
        Marker(needle: "dolby", display: "Dolby", wholeWord: false),
        Marker(needle: "doremi", display: "Doremi", wholeWord: false),
        Marker(needle: "dcp2000", display: "DCP2000", wholeWord: false),
        Marker(needle: "ims", display: "IMS", wholeWord: true),
        Marker(needle: "gdc", display: "GDC", wholeWord: true),
        Marker(needle: "christie", display: "Christie", wholeWord: false),
        Marker(needle: "xct", display: "Sony XCT", wholeWord: true),
        Marker(needle: "nec", display: "NEC", wholeWord: true),
        Marker(needle: "qube xp", display: "Qube XP", wholeWord: false),
        Marker(needle: "qubexp", display: "Qube XP", wholeWord: false),
        Marker(needle: "qube xi", display: "Qube Xi", wholeWord: false),
        Marker(needle: "qubexi", display: "Qube Xi", wholeWord: false),
        Marker(needle: "cinionic", display: "Cinionic", wholeWord: false),
    ]

    /// One certificate. Nil when it is a CA (not a recipient at all) or says
    /// nothing either way — the caller keeps its own default then.
    public static func classify(_ info: CertificateInfo) -> Verdict? {
        if info.isCertificateAuthority { return nil }

        let roles = self.roles(in: info.commonName)
        if roles.contains("CS") {
            return Verdict(kind: .facility,
                           reason: String(localized: "content-signer certificate (a KDM-issuing system)"))
        }

        let text = normalised([info.commonName, info.organization ?? ""].joined(separator: " "))
        if let system = issuingSystems.first(where: { matches($0, in: text) }) {
            let systemText = system.display
            return Verdict(kind: .facility,
                           reason: String(localized: "\(systemText) is a mastering or KDM-issuing system"))
        }

        let playback = roles.filter(playbackRoles.contains)
        if !playback.isEmpty {
            let rolesText = playback.joined(separator: " ")
            return Verdict(kind: .cinema,
                           reason: String(localized: "playback device certificate (role \(rolesText))"))
        }
        if let make = playbackMakes.first(where: { matches($0, in: text) }) {
            let makeText = make.display
            return Verdict(kind: .cinema,
                           reason: String(localized: "\(makeText) cinema playback equipment"))
        }
        return nil
    }

    /// A whole site. One mastering system among its devices makes it a
    /// facility — a lab may well keep a playback server for checking, but a
    /// cinema has no Clipster. Otherwise any playback device makes it a
    /// cinema; nothing recognisable, no verdict.
    public static func classify(devices: [KeyDevice]) -> Verdict? {
        classify(certificates: devices.map(\.certificate))
    }

    public static func classify(certificates: [CertificateInfo]) -> Verdict? {
        let verdicts = certificates.compactMap(classify)
        return verdicts.first { $0.kind == .facility } ?? verdicts.first { $0.kind == .cinema }
    }

    // MARK: Reading the name

    /// The ST 430-2 roles: the space-separated words before the first dot,
    /// upper-cased. A CN with no dot has none — "Projector 1" is not a role
    /// list.
    static func roles(in commonName: String) -> [String] {
        guard let dot = commonName.firstIndex(of: ".") else { return [] }
        return commonName[..<dot]
            .split(whereSeparator: \.isWhitespace)
            .map { $0.uppercased() }
            .filter { !$0.isEmpty && $0.allSatisfy(\.isLetter) }
    }

    /// Lower case, every run of punctuation and spaces one space, padded with
    /// a space at each end so a whole word can be looked for as " word ".
    static func normalised(_ text: String) -> String {
        var out = " "
        var lastWasSpace = true
        for ch in text.lowercased() {
            if ch.isLetter || ch.isNumber {
                out.append(ch)
                lastWasSpace = false
            } else if !lastWasSpace {
                out.append(" ")
                lastWasSpace = true
            }
        }
        if !lastWasSpace { out.append(" ") }
        return out
    }

    static func matches(_ marker: Marker, in normalisedText: String) -> Bool {
        marker.wholeWord ? normalisedText.contains(" \(marker.needle) ")
                         : normalisedText.contains(marker.needle)
    }
}
