import Foundation
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubDCPNaming
import AlphaDCPKit

// MARK: - A name against the export it names
//
// A CPL is written under its own title. A title is a statement — subtitle
// language, OV or VF, standard, frame rate, sound, aspect, version,
// territory — and it was typed for one export. Re-exported another way (an OV
// re-delivered as a VF with French subtitles added: the lab's daily case) the
// title would say `EN-XX…OV` on a package that is `EN-FR…VF`, which is the
// failure `NamingRules` records and which only QC after the export caught.
//
// So before an export every title in ISDCF form is compared with that export.
//
// One principle decides what is refused: **a package imported and exported
// again unchanged is never refused.** A delivered package named `S` on a
// 1998×1080 raster, `F` on 2048×1080, or with a sound or rate marker its
// files do not bear out, was named by whoever made it; nothing this app did
// made the name stale, and a refusal would hold a delivery over it.
//
// **Refused** — the export waits — only what this app's own action makes
// stale: the language of a subtitle track that exists (a track was added or
// changed here), OV or VF as chosen for this export, the standard chosen for
// this export. Update DCP, which changes no essence and keeps the package's
// type and standard, refuses the subtitle language alone (`refusedAtUpdate`).
//
// **A notice** — said in the name list, with a correction the operator may
// tick, never blocking Export, the queued job or Update DCP — for everything
// else:
//
// - what the files say otherwise: the picture's raster against the aspect
//   letter, the sound file's channel count against the sound code, the edit
//   rate against a stated frame rate;
// - a stored metadata field against the name (release territory, content
//   version). Neither side is changed unasked: the name is written as it is
//   and the Metadata tab's value as it is. The correction offered changes the
//   name, to the Metadata tab's value;
// - an absence the app cannot prove. No subtitle track is not "no
//   subtitles": burned-in ones cannot be seen. A name that says `EN-FR` over
//   no subtitle track is never corrected to `XX`; the correction offered is
//   the lower-case, burned-in form, `EN-fr`;
// - a date that is not today's.
//
// The content kind is never compared: the name's content type decides it, as
// it always has. A free-text title states nothing in ISDCF terms and is
// written as typed.
//
// Two rules keep a correction from doing harm:
//
// - A token is replaced only when its reading is certain: it must be, by
//   itself, a value of its field's vocabulary (a territory code, right after
//   a language field made of language codes; F, S or C; a sound code) and the
//   name with that one token replaced must read back as intended. Otherwise
//   nothing is judged or no correction is offered — a custom field before
//   the language (`…_F_HFR_EN-XX_INT_…`) was read as a territory and
//   overwritten with one.
// - The corrected name is the title with those tokens replaced where they
//   stand, and nothing else: never rebuilt from its parsed fields, which
//   lost whatever the parser does not model, and never re-dated unasked.

/// What an export makes true of one CPL, whatever its title says. Nil means
/// "not known, or not this export's to say": nothing is compared.
struct ExportNameFacts: Equatable {
    /// The CPL's subtitle language as a DCNC code — "FR" — or "XX" when it
    /// carries no subtitle (`ExportNaming.subtitleFact`).
    var subtitleLanguage: String?
    /// "OV" or "VF". Nil for Update DCP, which keeps the package's own.
    var packageType: String?
    var standard: DCPStandard?
    /// The edit rate, compared only when the name states one.
    var frameRate: Int?
    /// The sound track file's channel count, from the file itself.
    var audioChannels: Int?
    /// The picture container's letter ("F", "S", "C"), from the picture's
    /// own raster.
    var aspectLetter: String?
    /// The CPL's stored VersionNumber, when it is not the untouched default
    /// of 1 — only then did somebody, or a file, state it. Metadata, not a
    /// fact of the composition: a notice.
    var versionNumber: Int?
    /// The CPL's stored release territory, in either spelling (`001`, `INT`).
    /// Nil when none is stored. Metadata: a notice.
    var territory: String?
}

struct ExportNameCheck: Equatable {
    enum Field: String, CaseIterable {
        case subtitleLanguage, packageType, standard, frameRate, audio, aspect
        case version, territory

        /// How the Export window names it.
        var label: String {
            switch self {
            case .subtitleLanguage: return String(localized: "subtitle language")
            case .packageType: return String(localized: "OV/VF")
            case .standard: return String(localized: "standard")
            case .frameRate: return String(localized: "frame rate")
            case .audio: return String(localized: "sound")
            case .aspect: return String(localized: "aspect")
            case .version: return String(localized: "version")
            case .territory: return String(localized: "territory")
            }
        }
    }

    /// Something the name says that is not this export's to refuse.
    struct Notice: Equatable {
        enum Kind: Equatable {
            /// The Metadata tab holds another value (territory, version).
            case metadata
            /// The files say otherwise (raster, channel count, frame rate),
            /// or the package does and this is not an export that changes it
            /// (Update DCP: the standard).
            case essence
            /// The name states subtitles and the CPL has no subtitle track.
            case noSubtitleTrack
            /// A fact differs, but the token could not be read with
            /// certainty: nothing is refused and nothing is corrected.
            case unread
        }
        var field: Field
        var kind: Kind
        /// What the name says, as written.
        var said: String
        /// What the Metadata tab holds, as stored (`.metadata`), or what
        /// the files bear out, as the name would write it (`.essence`).
        var stored: String
        /// The token the optional correction would write in the NAME — the
        /// Metadata tab's value, or the burned-in form — or nil when no
        /// correction is offered. The metadata is never what changes.
        var offer: String?

        /// What the Export window says of it.
        var note: String {
            switch kind {
            case .metadata:
                return String(localized: "\(field.label): the name says \(said), the Metadata tab says \(stored). Both are written as they are.")
            case .essence:
                return String(localized: "\(field.label): the name says \(said), the files say \(stored). The name is written as it is.")
            case .noSubtitleTrack:
                return String(localized: "The name says \(said) subtitles and this CPL has no subtitle track. Burned-in subtitles are written in lower case.")
            case .unread:
                return String(localized: "\(field.label): this could not be read from the name with certainty, so the name is not corrected.")
            }
        }
    }

    /// The title as it would be written.
    var current: String
    /// The title with the refused tokens replaced, everything else as it
    /// stands — the date included, and what is only a notice. Equal to
    /// `current` when nothing is refused.
    var corrected: String
    /// `corrected` with today's date in place of the name's.
    var correctedDatedToday: String
    /// What contradicts a fact of this export: the export waits.
    var fields: [Field]
    /// What is said and not refused.
    var notices: [Notice] = []
    /// The name's date is not today's: said, not refused.
    var dateIsNotToday: Bool
    /// What it was checked against, to build the name the operator asks for.
    private var facts = ExportNameFacts()
    private var refusing = ExportNameCheck.refusedAtExport
    private var todayToken = ""

    var contradicts: Bool { !fields.isEmpty }

    /// What an export refuses when the name says otherwise: what the export
    /// itself decides, or what was changed in this app. Every other field is
    /// a notice.
    static let refusedAtExport: Set<Field> = [.subtitleLanguage, .packageType, .standard]
    /// What Update DCP refuses: it changes no essence and keeps the
    /// package's type and standard, so only a subtitle track changed here.
    static let refusedAtUpdate: Set<Field> = [.subtitleLanguage]

    /// The name to write: the refused tokens replaced, plus the notices'
    /// corrections the operator ticked (`applying`), dated today if asked.
    func proposed(applying: Set<Field> = [], datedToday: Bool = false) -> String {
        Self.rewrite(current, facts: facts, refusing: refusing, applying: applying,
                     dateToken: datedToday && dateIsNotToday ? todayToken : nil)
    }

    /// The channels a DCNC audio code needs: "51" six, "71" eight.
    static func channelsNeeded(byAudioCode code: String) -> Int? {
        switch code.uppercased() {
        case "10": return 1
        case "20": return 2
        case "51": return 6
        case "71": return 8
        default: return nil
        }
    }

    /// The largest DCNC audio code a track file of `channels` can carry.
    static func audioCode(channels: Int) -> String? {
        switch channels {
        case 8...: return "71"
        case 6...: return "51"
        case 2...: return "20"
        case 1: return "10"
        default: return nil
        }
    }

    /// The container letter of a picture raster: flat, scope or full.
    static func aspectLetter(storedWidth width: Int, height: Int) -> String? {
        switch (width, height) {
        case (1998, 1080), (3996, 2160): return "F"
        case (2048, 858), (4096, 1716): return "S"
        case (2048, 1080), (4096, 2160): return "C"
        default: return nil
        }
    }

    /// The picture's own raster letter — "2048 858" → "S" — or nil.
    static func aspectLetter(of composition: DCPComposition) -> String? {
        guard let raw = composition.reels.first(where: { $0.picture != nil })?.picture?.aspectRaw
        else { return nil }
        let parts = raw.split(separator: " ").compactMap { Int($0) }
        guard parts.count == 2 else { return nil }
        return aspectLetter(storedWidth: parts[0], height: parts[1])
    }

    /// True for a title in ISDCF form: one this check reads.
    static func isISDCFShaped(_ title: String) -> Bool {
        ISDCFNameParser.parse(title).contentType != nil
    }

    static func today(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: date)
    }

    /// The language of a DCNC code, without its region — "fr" for `FR` and
    /// for a regional French — so a name is not refused over a region.
    static func baseLanguage(ofDCNC code: String) -> String {
        let tag = ISDCFLanguageTable.bcp47(forDCNCTag: code) ?? code
        return (tag.split(separator: "-").first.map(String.init) ?? tag).lowercased()
    }

    /// The territory a name could state for a stored release territory: the
    /// registry's name code (`001` → `INT`, `GB` → `UK`), or nil when the
    /// stored value is not a code a name can carry (free text).
    static func nameTerritory(forStored stored: String?) -> String? {
        guard let code = DCPReleaseTerritory.parse(stored)?.isdcf,
              (2...3).contains(code.count), code.allSatisfy({ $0.isASCII && $0.isLetter })
        else { return nil }
        return code
    }

    /// A code a DCNC name's territory field can be: one of the registry's
    /// own (INT, UK, NAM, LAS…) or an ISO 3166 country.
    static func isTerritoryCode(_ code: String) -> Bool {
        let upper = code.uppercased()
        if DCPReleaseTerritory.differingCodes.contains(where: { $0.isdcf == upper }) { return true }
        return upper.count == 2 && Locale.Region.isoRegions.contains { $0.identifier == upper }
    }

    /// The territory a name certainly states: a territory code in the field
    /// right after its language field. Nil for anything less — a caption
    /// suffix, a second subtitle language or a custom field read as one.
    static func certainTerritory(of name: String) -> String? {
        let parsed = ISDCFNameParser.parse(name)
        guard parsed.contentType != nil else { return nil }
        return NameTokens(name, parsed: parsed).territoryIsCertain ? parsed.territory : nil
    }

    /// A code a DCNC name's language field is made of: `XX`, or a language.
    static func isLanguageCode(_ code: String) -> Bool {
        let upper = code.uppercased()
        return upper == ISDCFLanguageTable.noLanguageDCNC || ISDCFLanguageTable.isDCNCTag(upper)
    }

    /// The check of one name, or nil when there is nothing to say: a
    /// free-text title, or one that agrees with the export and is dated today.
    ///
    /// `refusing`: the fields whose contradiction makes the export wait
    /// (`refusedAtExport`, `refusedAtUpdate`); any other is a notice.
    static func check(_ name: String, against facts: ExportNameFacts,
                      refusing: Set<Field> = refusedAtExport,
                      today: Date = Date()) -> ExportNameCheck? {
        let parsed = ISDCFNameParser.parse(name)
        guard parsed.contentType != nil else { return nil }
        let tokens = NameTokens(name, parsed: parsed)
        let judged = judgements(parsed, tokens, facts, refusing)
        let todayToken = Self.today(today)
        let old = tokens.dateToken.map { $0 != todayToken } ?? false
        guard !judged.isEmpty || old else { return nil }
        var check = ExportNameCheck(
            current: name, corrected: name, correctedDatedToday: name,
            fields: judged.filter(\.refused).map(\.field),
            notices: judged.filter { !$0.refused }.map {
                Notice(field: $0.field, kind: $0.kind, said: $0.said, stored: $0.stored, offer: $0.offer)
            },
            dateIsNotToday: old, facts: facts, refusing: refusing, todayToken: todayToken)
        check.corrected = check.proposed()
        check.correctedDatedToday = check.proposed(datedToday: true)
        return check
    }

    /// `title` as the name of another CPL: its own tokens, the subtitle
    /// language of the CPL it is proposed for, today's date. For the copy of
    /// a CPL — the same film, kind, aspect, sound, territory, facility; what
    /// differs is the language it will carry, and the day it is made.
    ///
    /// The language is replaced only by one the copy is known to carry. A
    /// copy with no subtitle track keeps the field as its source wrote it:
    /// no track is not "no subtitles".
    static func proposal(from title: String, subtitleLanguage: String?,
                         today: Date = Date()) -> String? {
        let parsed = ISDCFNameParser.parse(title)
        guard parsed.contentType != nil else { return nil }
        let base = NameTokens(title, parsed: parsed)
        var tokens = base
        var expected = Reading(parsed)
        if let fact = subtitleLanguage?.uppercased(), !fact.isEmpty,
           fact != ISDCFLanguageTable.noLanguageDCNC,
           !subtitleCodes(of: parsed).contains(where: { baseLanguage(ofDCNC: $0.uppercased()) == baseLanguage(ofDCNC: fact) }) {
            _ = apply(.subtitles(fact), &tokens, &expected)
        }
        if Reading(ISDCFNameParser.parse(tokens.joined())) != expected {
            tokens = base
            expected = Reading(parsed)
        }
        var dated = tokens
        dated.replace(\.date, with: Self.today(today))
        if Reading(ISDCFNameParser.parse(dated.joined())) == expected { tokens = dated }
        return tokens.joined()
    }

    // MARK: Judging and rewriting

    /// One replacement in a name.
    private enum Edit: Equatable {
        case subtitles(String)
        /// The subtitle codes in lower case: burned into the picture.
        case burnedIn
        case packageType(String)
        case standard(DCPStandard)
        /// Nil: 24, which DCNC does not state.
        case frameRate(Int?)
        case audio(String)
        case aspect(String)
        case version(Int)
        case territory(String)
    }

    /// One thing the name says that the export, the files or the Metadata
    /// tab do not.
    private struct Judgement {
        var field: Field
        /// A field this export refuses, and a token read with certainty.
        var refused: Bool
        var kind = Notice.Kind.metadata
        var said = ""
        var stored = ""
        var edit: Edit?
        var offer: String?
    }

    /// The subtitle codes a name writes, `XX` left out.
    private static func subtitleCodes(of parsed: ISDCFNameParser) -> [String] {
        (parsed.subtitleField ?? "").split(whereSeparator: { $0 == "-" || $0 == "+" }).map(String.init)
            .filter { $0.uppercased() != ISDCFLanguageTable.noLanguageDCNC }
    }

    private static func judgements(_ parsed: ISDCFNameParser, _ tokens: NameTokens,
                                   _ facts: ExportNameFacts, _ refusing: Set<Field>) -> [Judgement] {
        var found: [Judgement] = []
        /// A fact the name says otherwise: refused where this export
        /// refuses the field, else a notice that the files say otherwise.
        func contradiction(_ field: Field, said: String, is stored: String, _ edit: Edit) -> Judgement {
            Judgement(field: field, refused: refusing.contains(field), kind: .essence,
                      said: said, stored: stored, edit: edit)
        }

        // Subtitles. Every code of the field counts (`EN-FR-NL`, `EN-FR+NL`
        // name two), and a regional code is the same language. A subtitle
        // track that exists is a fact. No subtitle track proves nothing:
        // burned-in subtitles cannot be seen, and open captions (OCAP) are in
        // the picture, closed ones (CCAP) in a caption track.
        if let fact = facts.subtitleLanguage?.uppercased(), !fact.isEmpty,
           parsed.subtitleField != nil {
            let codes = subtitleCodes(of: parsed)
            if fact == ISDCFLanguageTable.noLanguageDCNC {
                let rendered = codes.filter { $0 != $0.lowercased() }
                if !rendered.isEmpty, parsed.captions == nil {
                    found.append(Judgement(field: .subtitleLanguage, refused: false, kind: .noSubtitleTrack,
                                           said: rendered.joined(separator: "-"), edit: .burnedIn))
                }
            } else {
                let base = baseLanguage(ofDCNC: fact)
                if !codes.contains(where: { baseLanguage(ofDCNC: $0.uppercased()) == base }) {
                    found.append(contradiction(
                        .subtitleLanguage,
                        said: codes.isEmpty ? ISDCFLanguageTable.noLanguageDCNC : codes.joined(separator: "-"),
                        is: fact, .subtitles(fact)))
                }
            }
        }

        if let fact = facts.packageType?.uppercased(), let stated = parsed.packageType,
           stated != fact {
            found.append(contradiction(.packageType, said: stated, is: fact, .packageType(fact)))
        }

        if let stated = parsed.standard, let standard = facts.standard, stated != standard {
            func tag(_ standard: DCPStandard) -> String { standard == .interop ? "IOP" : "SMPTE" }
            found.append(contradiction(.standard, said: tag(stated), is: tag(standard), .standard(standard)))
        }

        if let stated = parsed.frameRate, let rate = facts.frameRate, stated != rate {
            // DCNC states the frame rate only when it is not 24.
            found.append(contradiction(.frameRate, said: "\(stated)", is: "\(rate)",
                              .frameRate(rate == 24 ? nil : rate)))
        }

        // Sound "says otherwise" only when the file has fewer channels than
        // the name needs: a 5.1 mix with HI and VI is eight channels, and
        // more channels than the name is not a contradiction.
        let statedAudio = parsed.audioConfig.flatMap { $0.split(separator: "-").first.map(String.init) }
        if let statedAudio, let needed = channelsNeeded(byAudioCode: statedAudio),
           let channels = facts.audioChannels, channels > 0, channels < needed,
           let code = audioCode(channels: channels) {
            found.append(contradiction(.audio, said: statedAudio.uppercased(), is: code, .audio(code)))
        }

        // The container's letter only: `S-239` in a flat container is `F-239`,
        // a scope image letterboxed in flat, and the ratio stays the image's.
        if let stated = parsed.aspect?.first.map(String.init), let letter = facts.aspectLetter?.uppercased(),
           stated.uppercased() != letter {
            found.append(contradiction(.aspect, said: stated.uppercased(), is: letter, .aspect(letter)))
        }

        // Metadata against the name: never refused. A version the name can
        // carry (a single digit, by the convention).
        if let fact = facts.versionNumber, (1...9).contains(fact),
           (parsed.versionNumber ?? 1) != fact {
            found.append(Judgement(field: .version, refused: false, kind: .metadata,
                                   said: "\(parsed.versionNumber ?? 1)", stored: "\(fact)",
                                   edit: .version(fact)))
        }

        // As territories, not as codes: `INT` is `001`, `UK` is `GB`. And
        // only a token that is certainly the territory.
        if tokens.territoryIsCertain, let stated = parsed.territory, let stored = facts.territory,
           let fact = nameTerritory(forStored: stored),
           DCPReleaseTerritory.parse(stated)?.isdcf != fact {
            found.append(Judgement(field: .territory, refused: false, kind: .metadata,
                                   said: stated, stored: stored, edit: .territory(fact)))
        }

        // Each replacement alone, read back: a token is corrected only when
        // that is certain. A refused field whose token is not is said, not
        // refused; a notice then offers no correction.
        let reading = Reading(parsed)
        for index in found.indices {
            guard let edit = found[index].edit else { continue }
            var trial = tokens
            var expected = reading
            if let at = apply(edit, &trial, &expected),
               Reading(ISDCFNameParser.parse(trial.joined())) == expected {
                found[index].offer = trial.token(at)
            } else {
                found[index].edit = nil
                if found[index].refused {
                    found[index].refused = false
                    found[index].kind = .unread
                }
            }
        }
        return found
    }

    /// Replace one token. The index of the token replaced, or nil when it is
    /// not there or is not a value of its field's vocabulary.
    private static func apply(_ edit: Edit, _ tokens: inout NameTokens, _ expected: inout Reading) -> Int? {
        switch edit {
        case .subtitles(let code):
            guard tokens.languageIsCertain,
                  let done = tokens.replaceSubtitles({ _ in [code] }) else { return nil }
            expected.languageField = done.field
            expected.subtitleField = done.subtitles
            return tokens.language
        case .burnedIn:
            guard tokens.languageIsCertain,
                  let done = tokens.replaceSubtitles({ $0.map { $0.lowercased() } }) else { return nil }
            expected.languageField = done.field
            expected.subtitleField = done.subtitles
            return tokens.language
        case .packageType(let fact):
            guard tokens.packageType != nil else { return nil }
            tokens.replace(\.packageType, with: fact)
            expected.packageType = fact
            // `VF-2` made an OV loses its number: there is one original version.
            expected.packageVersion = nil
            return tokens.packageType
        case .standard(let fact):
            guard tokens.standard != nil else { return nil }
            tokens.replace(\.standard, with: fact == .interop ? "IOP" : "SMPTE")
            expected.standard = fact
            return tokens.standard
        case .frameRate(let rate):
            guard tokens.replaceFrameRate(with: rate) else { return nil }
            expected.frameRate = rate
            return tokens.contentType
        case .audio(let code):
            guard let head = tokens.head(of: \.audio), channelsNeeded(byAudioCode: head) != nil,
                  let field = tokens.replaceHead(of: \.audio, with: code) else { return nil }
            expected.audioConfig = field.uppercased()
            return tokens.audio
        case .aspect(let letter):
            guard let head = tokens.head(of: \.aspect), ["F", "S", "C"].contains(head),
                  let field = tokens.replaceHead(of: \.aspect, with: letter) else { return nil }
            expected.aspect = field.uppercased()
            return tokens.aspect
        case .version(let version):
            guard tokens.replaceVersion(with: version) else { return nil }
            expected.versionNumber = version
            return tokens.contentType
        case .territory(let code):
            guard tokens.territoryIsCertain,
                  tokens.replaceHead(of: \.territory, with: code) != nil else { return nil }
            expected.territory = code
            return tokens.territory
        }
    }

    /// `name` with the refused tokens replaced, the notices in `applying`
    /// too, and the date when one is given. Read back whole: if the result
    /// does not say exactly what was meant, the name is left as it is.
    private static func rewrite(_ name: String, facts: ExportNameFacts, refusing: Set<Field>,
                                applying: Set<Field>, dateToken: String?) -> String {
        let parsed = ISDCFNameParser.parse(name)
        guard parsed.contentType != nil else { return name }
        let base = NameTokens(name, parsed: parsed)
        var tokens = base
        var expected = Reading(parsed)
        for judgement in judgements(parsed, base, facts, refusing)
        where judgement.refused || applying.contains(judgement.field) {
            if let edit = judgement.edit { _ = apply(edit, &tokens, &expected) }
        }
        if Reading(ISDCFNameParser.parse(tokens.joined())) != expected {
            tokens = base
            expected = Reading(parsed)
        }
        if let dateToken {
            var dated = tokens
            dated.replace(\.date, with: dateToken)
            if Reading(ISDCFNameParser.parse(dated.joined())) == expected { tokens = dated }
        }
        return tokens.joined()
    }

    // MARK: The naming helper's changes, written into a title
    //
    // Additions only: nothing above calls these, and the check's own rules,
    // notices and corrections are unchanged.

    /// `name`'s fields, each with the convention field it is placed as —
    /// nil for one that is not placed (an extra field). For drawing a name
    /// that was edited rather than built.
    static func labelledFields(of name: String) -> [(token: String, field: ISDCFNameBuilder.ISDCFField?)] {
        let tokens = NameTokens(name, parsed: ISDCFNameParser.parse(name))
        let places: [(Int?, ISDCFNameBuilder.ISDCFField)] = [
            (tokens.titleIndex, .title), (tokens.contentType, .contentType), (tokens.aspect, .aspectRatio),
            (tokens.language, .language), (tokens.territory, .territoryRating), (tokens.helperAudio, .audio),
            (tokens.resolution, .resolution), (tokens.studio, .studio), (tokens.date, .date),
            (tokens.facility, .facility), (tokens.standard, .standard), (tokens.packageType, .packageType),
        ]
        var byIndex: [Int: ISDCFNameBuilder.ISDCFField] = [:]
        for case let (index?, field) in places { byIndex[index] = field }
        return tokens.parts.enumerated().map { ($0.element, byIndex[$0.offset]) }
    }

    /// A field — or one part of a compound field — the naming helper
    /// changes in a title.
    enum HelperField: Hashable, CaseIterable {
        case title, contentType, version, dimension, customModifiers, aspect
        case audioLanguage, subtitles, captions, territory, rating
        case audio, resolution, studio, facility, packageType, date
    }

    /// What the operator means each field to say, taken from the helper's
    /// fields — never from a parse of a name built from them.
    struct HelperValues {
        var title = ""
        var contentType = ""
        var version: Int?
        var dimension: String?
        /// The custom modifiers as read when the helper opened, and as now.
        var modifiers: (old: [String], new: [String]) = ([], [])
        var aspect: String?
        var audioLanguage = ""
        /// The subtitle part's codes, case kept (`fr` is burned in).
        var subtitles: [String] = []
        var captions: String?
        /// The territory as the name writes it (`UK` for `GB`).
        var territory: String?
        var rating: String?
        var audio: String?
        var resolution: String?
        var studio: String?
        var facility: String?
        var packageType = ""
        var date: String?
    }

    /// Why a change cannot be written into a title.
    struct EditFailure: Error, Equatable {
        enum Reason: Equatable {
            /// The title has no place for it (a studio with no date to stand by).
            case noPlace
            /// Its token cannot be told with certainty from the fields around it.
            case uncertain
            /// Written, the title no longer reads as meant.
            case notReadBack
            /// A studio code the name's readers take for a resolution or a
            /// sound configuration (`2K`, `MOS`, `51…`): written before the
            /// date, it reads as no studio.
            case readsAsAnotherField(String)
        }
        var field: HelperField
        var reason: Reason
    }

    /// The places of a name the helper writes in.
    enum Slot: Hashable {
        case title, contentType, aspect, language, territory, audio, resolution
        case studio, date, facility, standard, packageType
    }

    /// The token each place of `name` holds, as the helper finds them.
    static func slots(of name: String) -> [Slot: String] {
        NameTokens(name, parsed: ISDCFNameParser.parse(name)).slotTokens()
    }

    /// `title` with only `fields` changed to what `values` says, each in
    /// its own token or part of a token — the audio code of `EN-fr` without
    /// its subtitles, the rating of `GB-12` without its territory. A field
    /// the title lacks is inserted at the convention's place; an emptied
    /// one is taken out with its separator. Every other token stays as
    /// written and where it is. After each change the title is read again,
    /// and every place must hold what was meant — the changed token, or the
    /// title's own — or the change is refused and named.
    static func edit(_ title: String, changing fields: Set<HelperField>,
                     to values: HelperValues) -> Result<String, EditFailure> {
        let parsed = ISDCFNameParser.parse(title)
        let order = HelperField.allCases.filter(fields.contains)
        guard parsed.contentType != nil else {
            return .failure(EditFailure(field: order.first ?? .title, reason: .uncertain))
        }
        var tokens = NameTokens(title, parsed: parsed)
        var expected = tokens.slotTokens()
        for field in order {
            if let reason = tokens.apply(field, values) {
                return .failure(EditFailure(field: field, reason: reason))
            }
            for slot in field.slots { expected[slot] = tokens.slotTokens()[slot] }
            let written = tokens.joined()
            guard NameTokens(written, parsed: ISDCFNameParser.parse(written)).slotTokens() == expected else {
                return .failure(EditFailure(field: field, reason: .notReadBack))
            }
        }
        return .success(tokens.joined())
    }

}

extension ExportNameCheck.HelperField {
    /// The places a change of this field writes in.
    var slots: [ExportNameCheck.Slot] {
        switch self {
        case .title: return [.title]
        case .contentType, .version, .dimension, .customModifiers: return [.contentType]
        case .aspect: return [.aspect]
        case .audioLanguage, .subtitles, .captions: return [.language]
        case .territory, .rating: return [.territory]
        case .audio: return [.audio]
        case .resolution: return [.resolution]
        case .studio: return [.studio]
        case .facility: return [.facility]
        case .packageType: return [.packageType]
        case .date: return [.date]
        }
    }
}

// MARK: - A name as the fields it is written in

/// What the parser reads from a name, for comparing two readings.
private struct Reading: Equatable {
    var title, contentType, dimension: String?
    var versionNumber, frameRate: Int?
    var aspect, languageField, audioLanguage, subtitleField, captions: String?
    var territory, rating, audioConfig, resolution, studio, facility: String?
    var standard: DCPStandard?
    var packageType: String?
    var packageVersion: Int?

    init(_ parsed: ISDCFNameParser) {
        title = parsed.title; contentType = parsed.contentType; dimension = parsed.dimension
        versionNumber = parsed.versionNumber; frameRate = parsed.frameRate
        aspect = parsed.aspect; languageField = parsed.languageField
        audioLanguage = parsed.audioLanguage; subtitleField = parsed.subtitleField
        captions = parsed.captions; territory = parsed.territory; rating = parsed.rating
        audioConfig = parsed.audioConfig; resolution = parsed.resolution
        studio = parsed.studio; facility = parsed.facility; standard = parsed.standard
        packageType = parsed.packageType; packageVersion = parsed.packageVersion
    }
}

/// A name split on its underscores, with the place of each field the check
/// may replace. Found the way `ISDCFNameParser` anchors them — the package
/// type, the standard and the date from the end — and, for the rest, by what
/// the parser read; `ExportNameCheck.check` reads every result back.
private struct NameTokens {
    private(set) var parts: [String]
    var packageType, standard, date, contentType, aspect, language, territory, audio: Int?
    /// Found for the naming helper (`locateHelperFields`), not by the
    /// check's rules above.
    var resolution, studio, facility, helperAudio: Int?

    init(_ name: String, parsed: ISDCFNameParser) {
        parts = name.components(separatedBy: "_")
        var live = parts.indices.filter { !parts[$0].isEmpty }
        guard live.count >= 4 else { return }
        live.removeFirst()   // the title
        if let last = live.last, ["OV", "VF"].contains(Self.head(parts[last])) {
            packageType = last
            live.removeLast()
        }
        if let last = live.last, ["IOP", "SMPTE"].contains(parts[last].uppercased()) {
            standard = last
            live.removeLast()
        }
        if let at = live.lastIndex(where: { parts[$0].count == 8 && parts[$0].allSatisfy(\.isNumber) }) {
            date = live[at]
            // studio _ DATE _ facility
            let around = [at - 1, at, at + 1].filter(live.indices.contains)
            live.removeSubrange(around.first!...around.last!)
        }
        var claimed = Set<Int>()
        func first(_ matches: (String) -> Bool) -> Int? {
            guard let found = live.first(where: { !claimed.contains($0) && matches(parts[$0]) })
            else { return nil }
            claimed.insert(found)
            return found
        }
        contentType = parsed.contentType.flatMap { type in first { Self.head($0) == type } }
        aspect = parsed.aspect.flatMap { aspect in first { $0.uppercased() == aspect } }
        audio = parsed.audioConfig.flatMap { audio in first { $0.uppercased() == audio } }
        language = parsed.languageField.flatMap { field in first { $0 == field } }
        territory = parsed.territory.flatMap { code in first { Self.head($0) == code } }
        locateHelperFields()
    }

    /// The naming helper's places the check does not need: audio (when the
    /// date's neighbours hid it), resolution, studio and facility — found by
    /// what they are and where they stand, empty slots included, so a name
    /// with no studio is not read as having one.
    private mutating func locateHelperFields() {
        var known = Set([titleIndex, packageType, standard, date, contentType, aspect, language, territory, audio]
            .compactMap { $0 })
        func free(_ index: Int) -> Bool { parts.indices.contains(index) && !known.contains(index) }
        let end = date ?? standard ?? packageType ?? parts.count
        // By what it is: with no studio and no resolution, the parser takes
        // the audio configuration before the date for the studio.
        helperAudio = audio ?? (0..<end).first { free($0) && Self.isAudioConfiguration(parts[$0]) }
        if let helperAudio { known.insert(helperAudio) }
        resolution = (0..<end).first { free($0) && Self.isResolution(parts[$0]) }
        if let resolution { known.insert(resolution) }
        guard let date else { return }
        // A resolution or an audio configuration before the date is not a
        // studio: the name has none.
        if free(date - 1), date - 1 > (titleIndex ?? 0), !Self.isResolution(parts[date - 1]),
           !Self.isAudioConfiguration(parts[date - 1]) {
            studio = date - 1
        }
        if free(date + 1) { facility = date + 1 }
    }

    static func isResolution(_ token: String) -> Bool { ["2K", "4K", "8K"].contains(token.uppercased()) }

    static func isAudioConfiguration(_ token: String) -> Bool {
        let head = Self.head(token)
        return ["10", "20", "51", "71", "MOS"].contains(head)
            || ISDCFNameBuilder.audioConfigs.contains { $0.code == token.uppercased() }
    }

    /// The token at each place found.
    func slotTokens() -> [ExportNameCheck.Slot: String] {
        let places: [(ExportNameCheck.Slot, Int?)] = [
            (.title, titleIndex), (.contentType, contentType), (.aspect, aspect), (.language, language),
            (.territory, territory), (.audio, helperAudio), (.resolution, resolution), (.studio, studio),
            (.date, date), (.facility, facility), (.standard, standard), (.packageType, packageType),
        ]
        var found: [ExportNameCheck.Slot: String] = [:]
        for case let (slot, index?) in places { found[slot] = parts[index] }
        return found
    }

    /// The title's place: the first field that is not empty.
    var titleIndex: Int? { parts.firstIndex { !$0.isEmpty } }

    private static let places: [WritableKeyPath<NameTokens, Int?>] = [
        \.packageType, \.standard, \.date, \.contentType, \.aspect, \.language,
        \.territory, \.audio, \.resolution, \.studio, \.facility, \.helperAudio,
    ]

    mutating func set(_ index: Int, to value: String) { parts[index] = value }

    /// Insert a field at `index`, as `field`; the places after it move up.
    mutating func insert(_ value: String, at index: Int, as field: WritableKeyPath<NameTokens, Int?>) {
        parts.insert(value, at: index)
        for place in Self.places {
            if let at = self[keyPath: place], at >= index { self[keyPath: place] = at + 1 }
        }
        self[keyPath: field] = index
    }

    /// Take a field out; the places after it move down.
    mutating func remove(_ index: Int) {
        parts.remove(at: index)
        for place in Self.places {
            guard let at = self[keyPath: place] else { continue }
            if at == index { self[keyPath: place] = nil } else if at > index { self[keyPath: place] = at - 1 }
        }
    }

    private static func head(_ field: String) -> String {
        (field.split(separator: "-").first.map(String.init) ?? field).uppercased()
    }

    func token(_ index: Int) -> String { parts[index] }

    /// The part of a field before its first hyphen, upper-cased.
    func head(of field: KeyPath<NameTokens, Int?>) -> String? {
        self[keyPath: field].map { Self.head(parts[$0]) }
    }

    /// The language field is one: an audio code and subtitle codes that are
    /// all language codes, with at most a caption suffix after them.
    var languageIsCertain: Bool {
        guard let index = language else { return false }
        var pieces = parts[index].components(separatedBy: "-")
        if pieces.count >= 3, let last = pieces.last,
           ISDCFNameParser.captionSuffixes.contains(last.uppercased()) { pieces.removeLast() }
        guard pieces.count >= 2 else { return false }
        return pieces.allSatisfy { piece in
            let codes = piece.components(separatedBy: "+")
            return codes.allSatisfy(ExportNameCheck.isLanguageCode)
        }
    }

    /// The territory field is one: a territory code, in the field right
    /// after a language field that is one. The parser places the two by
    /// position, so a custom field before the language is read as a
    /// territory — and was overwritten with one.
    var territoryIsCertain: Bool {
        guard let index = territory, let language, index == language + 1, languageIsCertain,
              let head = head(of: \.territory) else { return false }
        return ExportNameCheck.isTerritoryCode(head)
    }

    func joined() -> String { parts.joined(separator: "_") }

    var dateToken: String? { date.map { parts[$0] } }

    /// The whole field.
    mutating func replace(_ field: KeyPath<NameTokens, Int?>, with value: String) {
        guard let index = self[keyPath: field] else { return }
        parts[index] = value
    }

    /// The part before the first hyphen — `S` of `S-239`, `51` of
    /// `51-HI-VI`, `BE` of `BE-AL` — everything after it kept. The new field.
    @discardableResult
    mutating func replaceHead(of field: KeyPath<NameTokens, Int?>, with value: String) -> String? {
        guard let index = self[keyPath: field] else { return nil }
        let rest = parts[index].drop { $0 != "-" }
        parts[index] = value + rest
        return parts[index]
    }

    /// The subtitle part of the language field, transformed: the audio code
    /// and a caption suffix stay as written. The new field and its subtitle
    /// part.
    mutating func replaceSubtitles(_ transform: ([String]) -> [String]) -> (field: String, subtitles: String)? {
        guard let index = language else { return nil }
        var pieces = parts[index].components(separatedBy: "-")
        guard pieces.count >= 2 else { return nil }
        var suffix: String?
        if pieces.count >= 3, let last = pieces.last,
           ISDCFNameParser.captionSuffixes.contains(last.uppercased()) {
            suffix = last
            pieces.removeLast()
        }
        let subtitles = transform(Array(pieces.dropFirst()))
        guard !subtitles.isEmpty else { return nil }
        parts[index] = ([pieces[0]] + subtitles + (suffix.map { [$0] } ?? [])).joined(separator: "-")
        return (parts[index], subtitles.joined(separator: "-"))
    }

    /// Where the content type's `Version` and `FrameRate` modifiers stand —
    /// the order `ISDCFNameParser` reads them in:
    /// `Type[-Version][-Temp][-Pre][-RedBand][-TheatreChain][-Dimension]
    /// [-MasteringLuminance][-FrameRate]`.
    private func typeModifiers() -> (tokens: [String], versionSlot: Int, version: Int?,
                                     dimensionSlot: Int, frameRate: Int?)? {
        guard let index = contentType else { return nil }
        let tokens = parts[index].components(separatedBy: "-")
        guard !tokens.contains(where: \.isEmpty) else { return nil }
        func digits(_ text: String) -> Bool { !text.isEmpty && text.allSatisfy(\.isNumber) }
        var at = 1
        // RTG-F / RTG-T: the type itself carries a second token.
        if tokens[0].uppercased() == "RTG", at < tokens.count,
           ["F", "T"].contains(tokens[at].uppercased()) { at += 1 }
        let versionSlot = at
        var version: Int?
        func take(_ matches: (String) -> Bool) -> Int? {
            guard at < tokens.count, matches(tokens[at]) else { return nil }
            defer { at += 1 }
            return at
        }
        version = take { $0.count == 1 && digits($0) }
        _ = take { $0.caseInsensitiveCompare("Temp") == .orderedSame }
        _ = take { $0.caseInsensitiveCompare("Pre") == .orderedSame }
        _ = take { $0.caseInsensitiveCompare("RedBand") == .orderedSame }
        _ = take { $0.count == 1 && ($0.allSatisfy(\.isLetter) || digits($0)) }
        let dimensionSlot = at
        _ = take { ["2D", "3D"].contains($0.uppercased()) }
        _ = take { $0.lowercased().hasSuffix("fl") && digits(String($0.dropLast(2))) }
        let frameRate = take { digits($0) }
        return (tokens, versionSlot, version, dimensionSlot, frameRate)
    }

    /// `FTR-2-3D` → `FTR-3D`.
    mutating func removeVersion() -> Bool {
        guard let index = contentType, var found = typeModifiers() else { return false }
        if let at = found.version {
            found.tokens.remove(at: at)
            parts[index] = found.tokens.joined(separator: "-")
        }
        return true
    }

    /// Where `2D` or `3D` stands in the content type, wherever it is — after
    /// a custom modifier too, where the parser does not read it.
    private func dimensionIndex(in tokens: [String]) -> Int? {
        tokens.indices.dropFirst().first { ["2D", "3D"].contains(tokens[$0].uppercased()) }
    }

    /// `FTR-AltCut` → `FTR-3D-AltCut`, `FTR-3D` → `FTR-2D` or `FTR`.
    mutating func replaceDimension(with dimension: String?) -> Bool {
        guard let index = contentType, var found = typeModifiers() else { return false }
        let value = dimension.flatMap { $0.isEmpty ? nil : $0 }
        switch (dimensionIndex(in: found.tokens), value) {
        case (let at?, let value?): found.tokens[at] = value
        case (let at?, nil): found.tokens.remove(at: at)
        case (nil, let value?): found.tokens.insert(value, at: found.dimensionSlot)
        case (nil, nil): break
        }
        parts[index] = found.tokens.joined(separator: "-")
        return true
    }

    /// The custom modifiers `old` — found in order, by value, among the
    /// content type's modifiers other than its version and dimension —
    /// replaced by `new` where the first of them stood; with none before,
    /// `new` goes after the dimension (or the version), as the builder
    /// writes them. False when `old` is not there as read.
    mutating func replaceModifiers(_ old: [String], with new: [String]) -> Bool {
        guard let index = contentType, var found = typeModifiers() else { return false }
        let skipped = Set([found.version, dimensionIndex(in: found.tokens)].compactMap { $0 })
        var matched: [Int] = []
        for at in found.tokens.indices where at >= found.versionSlot && !skipped.contains(at) {
            if matched.count < old.count, found.tokens[at] == old[matched.count] { matched.append(at) }
        }
        guard matched.count == old.count else { return false }
        let place = matched.first
            ?? dimensionIndex(in: found.tokens).map { $0 + 1 }
            ?? found.version.map { $0 + 1 }
            ?? found.versionSlot
        for at in matched.reversed() { found.tokens.remove(at: at) }
        found.tokens.insert(contentsOf: new, at: min(place, found.tokens.count))
        parts[index] = found.tokens.joined(separator: "-")
        return true
    }

    /// `FTR` → `FTR-2`, `FTR-3-3D` → `FTR-2-3D`.
    mutating func replaceVersion(with version: Int) -> Bool {
        guard let index = contentType, var found = typeModifiers() else { return false }
        if let at = found.version {
            found.tokens[at] = "\(version)"
        } else {
            found.tokens.insert("\(version)", at: found.versionSlot)
        }
        parts[index] = found.tokens.joined(separator: "-")
        return true
    }

    /// `FTR-48` → `FTR-25`, or `FTR` when the rate is not to be stated.
    mutating func replaceFrameRate(with rate: Int?) -> Bool {
        guard let index = contentType, var found = typeModifiers(), let at = found.frameRate
        else { return false }
        if let rate {
            found.tokens[at] = "\(rate)"
        } else {
            found.tokens.remove(at: at)
        }
        parts[index] = found.tokens.joined(separator: "-")
        return true
    }
}

// MARK: - The naming helper's changes, token by token

extension NameTokens {
    typealias Reason = ExportNameCheck.EditFailure.Reason

    /// Write one field the helper changed. Nil when written; else why not.
    mutating func apply(_ field: ExportNameCheck.HelperField,
                        _ v: ExportNameCheck.HelperValues) -> Reason? {
        switch field {
        case .title:
            guard let index = titleIndex, !v.title.isEmpty else { return .noPlace }
            set(index, to: v.title)
        case .contentType:
            guard replaceHead(of: \.contentType, with: v.contentType) != nil else { return .noPlace }
        case .version:
            guard v.version.map({ replaceVersion(with: $0) }) ?? removeVersion() else { return .noPlace }
        case .dimension:
            guard replaceDimension(with: v.dimension) else { return .noPlace }
        case .customModifiers:
            guard replaceModifiers(v.modifiers.old, with: v.modifiers.new) else { return .uncertain }
        case .aspect:
            return place(\.aspect, v.aspect, after: [\.contentType])
        case .audioLanguage, .subtitles, .captions:
            guard let index = language else {
                // No language field: the whole field, from the fields.
                let whole = ([v.audioLanguage] + v.subtitles + (v.captions.map { [$0] } ?? []))
                    .joined(separator: "-")
                return place(\.language, whole, after: [\.aspect, \.contentType])
            }
            guard languageIsCertain else { return .uncertain }
            switch field {
            case .audioLanguage:
                guard replaceHead(of: \.language, with: v.audioLanguage) != nil else { return .noPlace }
            case .subtitles:
                guard !v.subtitles.isEmpty, replaceSubtitles({ _ in v.subtitles }) != nil else { return .noPlace }
            default:
                set(index, to: Self.withCaptions(token(index), v.captions))
            }
        case .territory, .rating:
            guard let index = territory else {
                guard let code = v.territory, !code.isEmpty else { return nil }
                // Placed by position, after a language field that is one.
                guard languageIsCertain else { return .uncertain }
                let whole = code + (v.rating.map { $0.isEmpty ? "" : "-\($0)" } ?? "")
                return place(\.territory, whole, after: [\.language])
            }
            guard territoryIsCertain else { return .uncertain }
            if field == .territory {
                guard let code = v.territory, !code.isEmpty else { remove(index); return nil }
                replaceHead(of: \.territory, with: code)
            } else {
                let head = token(index).split(separator: "-", maxSplits: 1).first.map(String.init) ?? ""
                set(index, to: head + (v.rating.map { $0.isEmpty ? "" : "-\($0)" } ?? ""))
            }
        case .audio:
            guard let index = helperAudio, let value = v.audio, !value.isEmpty else {
                return place(\.helperAudio, v.audio, after: [\.territory, \.language, \.aspect])
            }
            // `51-Atmos` made `71-ATMOS`: the head only, the rest as written.
            let old = token(index), tail = { (t: String) in t.drop { $0 != "-" } }
            if tail(old).uppercased() == tail(value).uppercased() {
                set(index, to: String(value.prefix { $0 != "-" }) + tail(old))
            } else {
                set(index, to: value)
            }
        case .resolution:
            return place(\.resolution, v.resolution, after: [\.helperAudio, \.territory, \.language])
        case .studio:
            guard let date else { return .noPlace }
            if let value = v.studio, !value.isEmpty,
               Self.isResolution(value) || Self.isAudioConfiguration(value) {
                return .readsAsAnotherField(value.uppercased())
            }
            if let index = studio {
                if let value = v.studio, !value.isEmpty { set(index, to: value) } else { remove(index) }
            } else if let value = v.studio, !value.isEmpty {
                insert(value, at: date, as: \.studio)
            }
        case .facility:
            guard let date else { return .noPlace }
            if let index = facility {
                if let value = v.facility, !value.isEmpty { set(index, to: value) } else { remove(index) }
            } else if let value = v.facility, !value.isEmpty {
                insert(value, at: date + 1, as: \.facility)
            }
        case .packageType:
            return place(\.packageType, v.packageType, after: [\.standard, \.date, \.facility])
        case .date:
            guard date != nil, let value = v.date else { return .noPlace }
            replace(\.date, with: value)
        }
        return nil
    }

    /// `field` set to `value`: replaced where it stands, taken out when
    /// empty, or inserted after the first of `after` the name has.
    private mutating func place(_ field: WritableKeyPath<NameTokens, Int?>, _ value: String?,
                                after: [WritableKeyPath<NameTokens, Int?>]) -> Reason? {
        let value = value.flatMap { $0.isEmpty ? nil : $0 }
        switch (self[keyPath: field], value) {
        case (let index?, let value?): set(index, to: value)
        case (let index?, nil): remove(index)
        case (nil, let value?):
            let anchors = after.compactMap { self[keyPath: $0] }
            guard let anchor = anchors.first else { return .noPlace }
            insert(value, at: anchor + 1, as: field)
        case (nil, nil): break
        }
        return nil
    }

    /// A language field with its caption suffix replaced, added or taken out.
    static func withCaptions(_ field: String, _ captions: String?) -> String {
        var pieces = field.components(separatedBy: "-")
        if pieces.count >= 3, let last = pieces.last,
           ISDCFNameParser.captionSuffixes.contains(last.uppercased()) { pieces.removeLast() }
        if let captions, !captions.isEmpty { pieces.append(captions) }
        return pieces.joined(separator: "-")
    }
}
