import Foundation
import AlphaSubDCPNaming
import AlphaSubDCPWrite

// MARK: - A release territory, in both spellings
//
// The same territory has two spellings in a DCP, and the Metadata tab did not
// say which it wanted (#42). The DCNC name writes the ISDCF code — INT for an
// international release, UK for the United Kingdom, BE, FR. The CPL's ST 429-16
// ReleaseTerritory is an RFC 5646 region subtag, where "the world" is the UN
// M.49 code 001 and the United Kingdom is GB (ISO 3166). Every other country
// is the same in both.
//
// (ISDCF territory registry: "DCNC Code (For CTT)" and "ReleaseTerritory Tag
// (For DCP Metadata)".)
//
// What the project stores and the window shows is what gets written. The
// mapping runs where a territory is typed or chosen — the naming helper
// stores the name code, the Metadata tab the CPL code, and both show what
// they produce — never on the way out: Update DCP rewrote a CPL's `UK` as
// `GB`, `be` as `BE`, and re-exported an imported `…_GB_…` name as `_UK_`,
// with nobody having touched the field. A stored or imported value the
// registry spells otherwise is left as it is and flagged with a fix
// (`cplFix`, `nameFix`).
//
// The registry's pairs live once, in AlphaShared
// (`DCPPackageWriter.CompositionMetadata.isdcfTerritoryPairs`): INT/001,
// UK/GB, NAM/003, LAS/419, ANT/AN, CS/RS, CUW/CW. Since AlphaShared's
// 2026-12 follow-ups its writer rule (`written`) applies them too — a stored
// UK reaches the CPL as GB — and its name builder writes the name code for a
// stored CPL tag (GB as UK). The CPL code taken from the naming helper when
// the CPL states none follows the same pairs (`cplCode(fromName:)`).

public struct DCPReleaseTerritory: Equatable, Sendable {

    /// The DCNC naming code: INT, UK, BE…
    public var isdcf: String
    /// What the CPL's ReleaseTerritory carries: 001, GB, BE…
    public var cpl: String
    /// The territory's name, when the code is one we can name.
    public var name: String?

    /// The pairs whose two spellings differ: (ISDCF, region subtag) — the
    /// shared registry table, not a copy of it.
    public static var differingCodes: [(isdcf: String, cpl: String)] {
        DCPPackageWriter.CompositionMetadata.isdcfTerritoryPairs.map { (isdcf: $0.name, cpl: $0.cpl) }
    }

    /// Either spelling, any case. nil for an empty value.
    public static func parse(_ raw: String?) -> DCPReleaseTerritory? {
        let code = raw?.trimmingCharacters(in: .whitespaces).uppercased() ?? ""
        guard !code.isEmpty else { return nil }
        if let pair = differingCodes.first(where: { $0.isdcf == code || $0.cpl == code }) {
            let name = pair.isdcf == "INT"
                ? String(localized: "International") : regionName(pair.cpl)
            return DCPReleaseTerritory(isdcf: pair.isdcf, cpl: pair.cpl, name: name)
        }
        let cpl = DCPPackageWriter.CompositionMetadata.releaseTerritory(isdcf: code) ?? code
        return DCPReleaseTerritory(isdcf: code, cpl: cpl, name: regionName(code))
    }

    /// What every writer puts in ReleaseTerritory for a stored value: the
    /// shared writer's rule — trimmed, a registry name code as its CPL tag
    /// (INT as 001, UK as GB), anything else as written.
    public static func written(_ stored: String?) -> String? {
        DCPPackageWriter.CompositionMetadata.releaseTerritory(isdcf: stored)
    }

    /// The CPL's ReleaseTerritory when the CPL states none and the naming
    /// helper's code stands in: INT → 001, UK → GB (the registry pairs), any
    /// case; anything else trimmed and unchanged.
    public static func cplCode(fromName name: String?) -> String? {
        DCPPackageWriter.CompositionMetadata.cplReleaseTerritory(isdcfName: name)
    }

    /// A territory typed or chosen in the Metadata tab, as the CPL code to
    /// store: 001, GB, BE. Empty is nil.
    public static func cplInput(_ typed: String) -> String? {
        parse(typed).map { recognised(typed) ? $0.cpl : typed.trimmingCharacters(in: .whitespaces) }
    }

    /// A territory typed or chosen in the naming helper, as the name code to
    /// store: INT, UK, BE.
    public static func nameInput(_ typed: String) -> String {
        guard recognised(typed), let territory = parse(typed) else {
            return typed.trimmingCharacters(in: .whitespaces)
        }
        return territory.isdcf
    }

    /// The registry's CPL code for a stored ReleaseTerritory that is not
    /// written as the registry asks (`UK`, `be`), nil when it is or when the
    /// value is not a code we recognise.
    public static func cplFix(for stored: String?) -> String? {
        guard let stored, recognised(stored), let territory = parse(stored) else { return nil }
        return territory.cpl == written(stored) ? nil : territory.cpl
    }

    /// A stored ReleaseTerritory the writer changes on the way out — an
    /// imported CPL's `UK`, an ISDCF name code where the CPL takes a region
    /// subtag, written `GB`; the same for every pair of the shared registry
    /// (INT as 001…). What it says and what will be written; nil when they
    /// are the same, which is the case for any territory the operator set:
    /// the Metadata tab stores the CPL code (`cplInput`).
    public static func exportCorrection(of stored: String?) -> (stated: String, written: String)? {
        guard let stated = stored?.trimmingCharacters(in: .whitespaces), !stated.isEmpty,
              let out = written(stored), out != stated else { return nil }
        return (stated, out)
    }

    /// The registry's name code for a naming-helper territory that is not
    /// spelled as the registry asks (`GB`, `001`, `be`), nil when it is.
    public static func nameFix(for named: String?) -> String? {
        guard let named, recognised(named), let territory = parse(named) else { return nil }
        let trimmed = named.trimmingCharacters(in: .whitespaces)
        return territory.isdcf == trimmed ? nil : territory.isdcf
    }

    /// A two-letter code or one of the registry pairs — not free text, which
    /// is never rewritten.
    private static func recognised(_ raw: String) -> Bool {
        let code = raw.trimmingCharacters(in: .whitespaces).uppercased()
        if differingCodes.contains(where: { $0.isdcf == code || $0.cpl == code }) { return true }
        return code.count == 2 && code.allSatisfy { $0.isASCII && $0.isLetter }
    }

    /// The naming helper's quick picks, as name codes: United Kingdom is UK.
    public static var nameOptions: [(code: String, name: String)] {
        ISDCFNameBuilder.commonTerritories.map { (nameInput($0.code), $0.name) }
    }

    /// "001 (International)", "UK (United Kingdom)", "Worldwide": a code as
    /// it is, with the territory's name when it has one.
    public static func describe(_ code: String) -> String {
        parse(code)?.name.map { "\(code) (\($0))" } ?? code
    }

    /// "001 (International)": what the CPL's ReleaseTerritory says.
    public var cplLabel: String {
        name.map { "\(cpl) (\($0))" } ?? cpl
    }

    /// "INT (International)": what a DCNC name says.
    public var isdcfLabel: String {
        name.map { "\(isdcf) (\($0))" } ?? isdcf
    }

    /// "International (INT · 001)", "Belgium (BE)": a menu entry.
    public var menuLabel: String {
        let codes = isdcf == cpl ? isdcf : "\(isdcf) · \(cpl)"
        return name.map { "\($0) (\(codes))" } ?? codes
    }

    /// True when the CPL's stated territory and the naming helper's are
    /// different releases. The package name takes its territory from the
    /// naming helper alone, so typing FR in the Metadata tab left the export
    /// named `…_INT_…` with ReleaseTerritory FR, under a caption that promised
    /// FR in both.
    public static func nameAndCPLDisagree(cpl stated: String?, name naming: String?) -> Bool {
        guard let stated = parse(stated), let named = parse(naming) else { return false }
        return stated.isdcf != named.isdcf
    }

    /// The territories the naming helper offers, in its order.
    public static var common: [DCPReleaseTerritory] {
        ISDCFNameBuilder.commonTerritories.compactMap { parse($0.code) }
    }

    private static func regionName(_ code: String) -> String? {
        guard code.count == 2, code.allSatisfy({ $0.isLetter }) else { return nil }
        return Locale.current.localizedString(forRegionCode: code)
    }
}
