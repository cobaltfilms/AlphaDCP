import Foundation
import AlphaSubDCPNaming
import AlphaSubDCPRead

// MARK: - What a CPL tab says
//
// The Composition pane has one tab per CPL. A tab used to read "CPL n (EN-FR)"
// with the two halves from two places: the audio code from the CPL's name and
// the subtitle code from the subtitles assigned to its reels (or the reel
// editor's language picker). A CPL named `…_EN-NL_…` whose reels still held a
// French subtitle therefore read "(EN-FR)" — a code that is in neither the
// name nor the package that will be written under that name (GitHub issue
// cobaltfilms/AlphaDCP#21).
//
// The rule now:
//   1. The language codes come from the CPL's name when it parses as an ISDCF
//      name with a language field — the name is what the operator typed and
//      what the package is called. Shown exactly as written: in DCNC the case
//      is information (`EN-fr` is burned-in or partial subtitles), so it must
//      not be folded into `EN-FR`. Which field is the language field is
//      AlphaShared's parser's call (`ISDCFNameParser.languageField`): by
//      position, and a lone candidate only when every code is in the DCNC
//      registry, so a territory and rating such as `US-PG` is not read as a
//      language — a wrong language on a tab is worse than none.
//   2. Otherwise they come from what the composition holds: the sound's
//      language and the subtitle language (explicit choice, else assigned
//      subtitle). Subtitles alone show their code alone: an audio "XX" would
//      claim there is no dialogue.
//   3. Among the project's CPLs, every other name field that differs between
//      them (5.1 vs 7.1, 2D vs 3D, scope vs flat, territory, OV vs VF…) is
//      appended, and only those, so the tabs stay short.
//   4. The tab's number is always on it, before the codes ("2 · EN-FR"):
//      the export warnings and findings speak of "CPL 2", and two tabs that
//      read the same are told apart by it. A tab with nothing else to say
//      reads "CPL n".
//
// Pure, so the rule is tested without a window; the tab strip only draws it.

public enum CPLTabLabel {

    /// One tab's number, text and tooltip.
    public struct Label: Equatable, Sendable {
        /// The tab's position from 1 — "CPL 2" in the export's warnings.
        public var ordinal: Int
        /// What the tab shows after its number: "EN-FR", "EN-FR · 7.1"; or
        /// "CPL 3" when nothing is known, which carries the number itself.
        public var text: String
        /// The tooltip: the tab's position and the CPL's whole name, because
        /// the tab is truncated.
        public var help: String

        /// Whether the number is drawn before `text` — not when the text is
        /// already "CPL n".
        public var showsOrdinal: Bool { text != CPLTabLabel.position(ordinal - 1) }

        /// The tab as one line: "2 · EN-FR", "CPL 3".
        public var display: String {
            showsOrdinal ? "\(ordinal)\(CPLTabLabel.separator)\(text)" : text
        }
    }

    /// Joins the parts of a label.
    public static let separator = " · "

    /// The labels of a project's CPL tabs, in tab order.
    ///
    /// - Parameter trackLanguage: the BCP-47 language of a project subtitle
    ///   track, for subtitles assigned from the project (they carry the
    ///   track's id, not its language).
    public static func labels(for compositions: [DCPComposition],
                              trackLanguage: (UUID) -> String?) -> [Label] {
        let names = compositions.map { ParsedName($0.title) }

        // The fields that tell this project's CPLs apart. Only names that
        // parse take part: a CPL still called "CPL 2" has no fields, and
        // counting its blanks as a difference would put "5.1" on every other
        // tab.
        let parsedNames = names.filter(\.isISDCF)
        let differing = DistinguishingField.allCases.filter { field in
            Set(parsedNames.map { field.value(in: $0.fields) }).count > 1
        }

        let texts: [String] = compositions.indices.map { index in
            var parts: [String] = []
            if let codes = languageCodes(of: compositions[index], name: names[index],
                                         trackLanguage: trackLanguage) {
                parts.append(codes)
            }
            if names[index].isISDCF {
                for field in differing {
                    if let value = field.value(in: names[index].fields) {
                        parts.append(field.display(value))
                    }
                }
            }
            return parts.isEmpty ? position(index) : parts.joined(separator: separator)
        }

        // Two tabs reading the same are told apart by their numbers.
        return compositions.indices.map { index in
            let title = compositions[index].title
            let help = title.isEmpty ? position(index) : position(index) + " — " + title
            return Label(ordinal: index + 1, text: texts[index], help: help)
        }
    }

    /// "CPL 3" — the tab's position, which is also its export order.
    public static func position(_ index: Int) -> String { "CPL \(index + 1)" }

    // MARK: Language codes

    /// "EN-FR" from the name, else from the content, else nil.
    static func languageCodes(of composition: DCPComposition, name: ParsedName,
                              trackLanguage: (UUID) -> String?) -> String? {
        if name.isISDCF, let field = name.languageField { return field }
        let audio = soundLanguage(of: composition)
        let subtitle = subtitleLanguage(of: composition, trackLanguage: trackLanguage)
            ?? copiedNameLanguage(of: composition)
        switch (audio, subtitle) {
        case let (audio?, subtitle?): return "\(audio)-\(subtitle)"
        case let (audio?, nil): return composition.hasSubtitles ? audio : "\(audio)-XX"
        case let (nil, subtitle?): return subtitle == "XX" ? nil : subtitle
        case (nil, nil): return nil
        }
    }

    /// A copy not named yet ("CPL 2") whose subtitles state no language: the
    /// subtitle language the name it was copied from said. Its content is
    /// that CPL's, and a subtitle file's language is often only in the name:
    /// the copy of an "EN-EN" CPL read "EN". Only for a CPL not named yet —
    /// once named, its own name is read (above), and a name it no longer
    /// carries is not a fact about it.
    static func copiedNameLanguage(of composition: DCPComposition) -> String? {
        guard composition.hasSubtitles, DCPPackageName.isUnnamedCPLTitle(composition.title),
              let claimed = composition.titleLanguage?.trimmingCharacters(in: .whitespaces),
              !claimed.isEmpty, claimed.uppercased() != "XX" else { return nil }
        return claimed.uppercased()
    }

    /// The DCNC code of the first sound that states its language.
    static func soundLanguage(of composition: DCPComposition) -> String? {
        for reel in composition.reels {
            if let raw = reel.sound?.language, let code = dcnc(raw) { return code }
        }
        return nil
    }

    /// The subtitle language the composition holds: the reel editor's explicit
    /// choice (a deliberate "XX" included), else the first assigned subtitle's.
    /// Not the imported package's `titleLanguage`: that is what an old name
    /// said, and the name is read above when it still says it.
    static func subtitleLanguage(of composition: DCPComposition,
                                 trackLanguage: (UUID) -> String?) -> String? {
        if let explicit = composition.language, !explicit.isEmpty { return explicit.uppercased() }
        for reel in composition.reels {
            guard let subtitle = reel.subtitle else { continue }
            if let id = subtitle.sourceTrackID, let raw = trackLanguage(id), let code = dcnc(raw) {
                return code
            }
            if let raw = subtitle.language, let code = dcnc(raw) { return code }
        }
        return nil
    }

    private static func dcnc(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        return ISDCFLanguageTable.dcnc(forBCP47: trimmed) ?? trimmed.uppercased()
    }

    // MARK: The name

    /// A CPL name read through AlphaShared's DCNC parser, language field
    /// included: the parser reads it by position and keeps it as written.
    struct ParsedName {
        /// The name's other fields. Its `audioLanguage`/`subtitleLanguage`
        /// are not used: `languageField` is.
        let fields: ISDCFNameParser
        /// The language field as written in the name, "EN-fr", "EN-EN-CCAP";
        /// nil when no field is one.
        let languageField: String?
        /// The name is a DCNC name: it has the convention's fields and at
        /// least one of them was recognised. "CPL 2", "Feature" or a
        /// half-typed "AQuietSea_FTR" are not.
        let isISDCF: Bool

        init(_ title: String) {
            // The parser reads nothing but the title below four fields.
            let fieldCount = title.split(separator: "_").count
            var fields = ISDCFNameParser.parse(title)
            languageField = fields.languageField
            fields.audioLanguage = nil
            fields.subtitleLanguage = nil
            self.fields = fields

            isISDCF = fieldCount >= 4 && (languageField != nil || fields.contentType != nil
                || fields.aspect != nil || fields.audioConfig != nil
                || fields.resolution != nil || fields.standard != nil
                || fields.packageType != nil)
        }
    }

    /// Whether a name field is a DCNC language field, by AlphaShared's rule:
    /// audio, one or two subtitle positions (each a code or a `+`-joined
    /// list, or XX for none), an optional CCAP/OCAP/OPNCAP suffix, every code
    /// in the ISDCF registry. Asked of the parser with the field as the only
    /// candidate of a name, which is where the registry decides.
    static func isLanguageField(_ field: String) -> Bool {
        guard !field.contains("_") else { return false }
        return ISDCFNameParser.parse("T_FTR_\(field)_51").languageField == field
    }

    /// The name fields that can tell versions of one package apart, in the
    /// order a DCNC name writes them. Not the title (it is in the tooltip,
    /// and too long for a tab), the studio, date, facility or standard (they
    /// describe the package, not one version of it).
    enum DistinguishingField: CaseIterable {
        case contentType, dimension, frameRate, aspect, territory, audio, resolution, packageType

        /// The field's value in a name, normalised so that case does not count
        /// as a difference; nil when the name does not state it.
        func value(in name: ISDCFNameParser) -> String? {
            switch self {
            case .contentType:
                guard let type = name.contentType else { return nil }
                return name.versionNumber.map { "\(type)-\($0)" } ?? type
            case .dimension: return name.dimension
            case .frameRate: return name.frameRate.map(String.init)
            case .aspect: return name.aspect
            case .territory:
                guard let territory = name.territory else { return nil }
                return name.rating.map { "\(territory)-\($0)" } ?? territory
            case .audio: return name.audioConfig?.uppercased()
            case .resolution: return name.resolution
            case .packageType:
                guard let type = name.packageType else { return nil }
                return name.packageVersion.map { "\(type)-\($0)" } ?? type
            }
        }

        /// How the value reads on a tab: the sound as "5.1", "7.1 ATMOS".
        func display(_ value: String) -> String {
            switch self {
            case .audio: return CPLTabLabel.audioDisplay(value)
            case .frameRate: return "\(value) fps"
            default: return value
            }
        }
    }

    /// "51" → "5.1", "71-ATMOS" → "7.1 ATMOS", "MOS" → "MOS".
    static func audioDisplay(_ code: String) -> String {
        var tokens = code.split(separator: "-").map(String.init)
        guard let head = tokens.first else { return code }
        if head.count == 2, head.allSatisfy(\.isNumber) {
            tokens[0] = "\(head.prefix(1)).\(head.suffix(1))"
        }
        guard tokens.count > 1 else { return tokens[0] }
        return tokens[0] + " " + tokens.dropFirst().joined(separator: "-")
    }
}
