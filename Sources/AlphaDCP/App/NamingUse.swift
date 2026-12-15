import Foundation
import AlphaSubDCPNaming
import AlphaSubDCPRead
import AlphaDCPKit

// MARK: - What the naming helper's Use writes
//
// The helper's fields can always be built into a whole name, but a whole
// name is not what an operator who opens the helper on an existing title
// and changes its facility asks for: the builder re-dates it, cuts the
// title to 14 characters, writes `FTR-Temp-3D` as `FTR-3D-Temp`, drops a
// `3D` it did not read, upper-cases `51-Atmos` and writes the export's OV
// over a `_VF`. So on a title the convention's parser reads, Use writes only
// the fields changed in the helper, token by token, with the name check's
// engine (`ExportNameCheck.edit`); everything else stays as written.
//
// The whole name is written only for a CPL with no name yet, a title that
// is not a convention name, or when the operator asks for it. When the
// changes cannot be placed in the title and read back, the helper says so
// and offers the whole name; it never writes it unasked.

enum NamingUse {
    typealias Field = ExportNameCheck.HelperField

    /// What Use writes, and why.
    enum Outcome: Equatable {
        /// The existing title, with only the changed fields replaced.
        case edited(String)
        /// The whole name the fields build.
        case built(String, Reason)
        /// A change cannot be written into the existing title: Use waits for
        /// the operator to choose the whole name (`built`). `failure` names
        /// the field and why.
        case cannotEdit(built: String, failure: ExportNameCheck.EditFailure)

        /// What Use writes; nil while it waits for a choice.
        var name: String? {
            switch self {
            case .edited(let name), .built(let name, _): return name
            case .cannotEdit: return nil
            }
        }
    }

    enum Reason: Equatable {
        /// A CPL with no name yet ("CPL 2", or empty), or the package's
        /// computed name.
        case unnamed
        /// Free text, or a title the parser does not read.
        case notAConventionName
        /// The operator chose "Rebuild Name".
        case rebuildAsked
    }

    /// A field whose value is not what the title says: the title says
    /// `said`, or nothing (`said` nil).
    ///
    /// When it is one of the name check's notices (`notice`), "Write It"
    /// writes the notice's own correction, `offer` — the token the Export
    /// window's correction writes — and nothing when it offers none. Else
    /// it writes the field's value.
    struct Disagreement: Equatable {
        var said: String?
        var notice: ExportNameCheck.Field? = nil
        var offer: String? = nil

        /// Whether "Write It" has anything to write.
        var canWrite: Bool { notice == nil || offer != nil }
    }

    /// What the helper writes for `original` — the title it opened on, nil
    /// for none — given the fields as it opened (`opened`) and as they are
    /// (`current`), the builder for `current`, and the fields the operator
    /// asked to write although unchanged (`written`, "Write it"). `facts`:
    /// what the CPL stores and carries, as the Export window checks its
    /// name against (`disagreements`).
    static func outcome(original: String?, opened: ISDCFNameModel.Fields,
                        current: ISDCFNameModel.Fields, builder: ISDCFNameBuilder,
                        written: Set<Field> = [], facts: ExportNameFacts? = nil,
                        datedToday: Bool, rebuild: Bool,
                        today: Date = Date()) -> Outcome {
        let built = builder.builtName()
        guard let original, !original.isEmpty, !DCPPackageName.isUnnamedCPLTitle(original) else {
            return .built(built, .unnamed)
        }
        guard ExportNameCheck.isISDCFShaped(original) else { return .built(built, .notAConventionName) }
        if rebuild { return .built(built, .rebuildAsked) }
        let changed = changedFields(from: opened, to: current)
        var fields = changed
        // A notice's "Write It" writes the notice's correction, exactly as
        // the Export window would; any other writes the field's value. A
        // field the operator edited writes what was typed.
        let rows = disagreements(original: original, opened: opened, facts: facts)
        var applying = Set<ExportNameCheck.Field>()
        for field in written where !changed.contains(field) {
            if let row = rows[field], let notice = row.notice {
                if row.offer != nil { applying.insert(notice) }
            } else {
                fields.insert(field)
            }
        }
        var base = original
        if !applying.isEmpty, let facts,
           let check = ExportNameCheck.check(original, against: facts, refusing: [], today: today) {
            base = check.proposed(applying: applying)
        }
        var values = self.values(of: current, opened: opened, builder: builder)
        let todayToken = ExportNameCheck.today(today)
        if datedToday, dateToken(of: base) != todayToken {
            fields.insert(.date)
            values.date = todayToken
        }
        guard !fields.isEmpty else { return .edited(base) }
        switch ExportNameCheck.edit(base, changing: fields, to: values) {
        case .success(let name): return .edited(name)
        case .failure(let failure): return .cannotEdit(built: built, failure: failure)
        }
    }

    /// The convention fields, and parts of fields, the operator changed. The
    /// frame rate is not one: it is the composition's.
    static func changedFields(from opened: ISDCFNameModel.Fields,
                              to current: ISDCFNameModel.Fields) -> Set<Field> {
        var fields = Set<Field>()
        func written(_ f: ISDCFNameModel.Fields) -> Int? {
            f.versionNumber > 1 || f.showsVersionOne ? f.versionNumber : nil
        }
        if opened.title != current.title { fields.insert(.title) }
        if opened.contentType != current.contentType { fields.insert(.contentType) }
        if written(opened) != written(current) { fields.insert(.version) }
        if opened.dimension != current.dimension { fields.insert(.dimension) }
        if opened.customModifiers != current.customModifiers { fields.insert(.customModifiers) }
        if opened.aspectRatio != current.aspectRatio { fields.insert(.aspect) }
        if opened.audioLanguage != current.audioLanguage { fields.insert(.audioLanguage) }
        if opened.subtitleLanguage != current.subtitleLanguage
            || opened.preservesSubtitleCase != current.preservesSubtitleCase { fields.insert(.subtitles) }
        if opened.captions != current.captions { fields.insert(.captions) }
        if opened.territory != current.territory { fields.insert(.territory) }
        if opened.rating != current.rating { fields.insert(.rating) }
        if opened.audioConfig != current.audioConfig { fields.insert(.audio) }
        if opened.resolution != current.resolution { fields.insert(.resolution) }
        if opened.studio != current.studio { fields.insert(.studio) }
        if opened.facility != current.facility { fields.insert(.facility) }
        if opened.packageType != current.packageType || opened.packageVersion != current.packageVersion {
            fields.insert(.packageType)
        }
        return fields
    }

    /// What each field means to write, as the builder spells it from the
    /// fields — its segments, not a parse of the name it builds.
    static func values(of current: ISDCFNameModel.Fields, opened: ISDCFNameModel.Fields,
                       builder: ISDCFNameBuilder) -> ExportNameCheck.HelperValues {
        var segments: [ISDCFNameBuilder.ISDCFField: String] = [:]
        for segment in builder.segments() { segments[segment.field] = segment.value }
        func value(_ field: ISDCFNameBuilder.ISDCFField) -> String? {
            segments[field].flatMap { $0.isEmpty ? nil : $0 }
        }
        var v = ExportNameCheck.HelperValues()
        v.title = segments[.title] ?? ""
        v.contentType = current.contentType.uppercased()
        v.version = current.versionNumber > 1 || current.showsVersionOne ? current.versionNumber : nil
        v.dimension = current.dimension.isEmpty ? nil : current.dimension.uppercased()
        v.modifiers = (tokens(opened.customModifiers),
                       tokens(customModifiers(of: current, typeField: segments[.contentType] ?? "")))
        v.aspect = value(.aspectRatio)
        var language = (segments[.language] ?? "").components(separatedBy: "-")
        if !current.captions.isEmpty, language.count >= 3 { language.removeLast() }
        v.audioLanguage = language.first ?? ""
        v.subtitles = Array(language.dropFirst())
        v.captions = current.captions.isEmpty ? nil : current.captions.uppercased()
        v.territory = value(.territoryRating).map { String($0.prefix { $0 != "-" }) }
        v.rating = current.rating.isEmpty ? nil : current.rating
        v.audio = value(.audio)
        v.resolution = value(.resolution)
        v.studio = value(.studio)
        v.facility = value(.facility)
        v.packageType = segments[.packageType] ?? ""
        return v
    }

    /// What `original` says that the CPL does not, and the fields it does
    /// not say at all. `facts` are the Export window's for this CPL — what
    /// it stores in the Metadata tab and what it carries
    /// (`ExportWindowRequests.facts`) — and the comparison is the name
    /// check's own (`ExportNameCheck.check`): a row is the Export window's
    /// notice, and its "Write It" the notice's correction. Not the fields
    /// as the helper opened: for what the title states, they are the
    /// title's own values, and `FTR-2` over a stored 3 said nothing.
    static func disagreements(original: String?, opened: ISDCFNameModel.Fields,
                              facts: ExportNameFacts?) -> [Field: Disagreement] {
        guard let original, ExportNameCheck.isISDCFShaped(original) else { return [:] }
        var found: [Field: Disagreement] = [:]
        let notices = facts.flatMap { ExportNameCheck.check(original, against: $0, refusing: [])?.notices } ?? []
        for notice in notices {
            let row = Disagreement(said: notice.said, notice: notice.field, offer: notice.offer)
            switch notice.field {
            case .subtitleLanguage: found[.subtitles] = row
            case .packageType: found[.packageType] = row
            case .version: found[.version] = row
            case .territory: found[.territory] = row
            case .standard, .frameRate, .audio, .aspect: break
            }
        }
        // What the name leaves out.
        let slots = ExportNameCheck.slots(of: original)
        let absent: [(Field, ExportNameCheck.Slot, String)] = [
            (.aspect, .aspect, opened.aspectRatio), (.audioLanguage, .language, opened.audioLanguage),
            (.territory, .territory, opened.territory), (.audio, .audio, opened.audioConfig),
            (.resolution, .resolution, opened.resolution), (.studio, .studio, opened.studio),
            (.facility, .facility, opened.facility),
        ]
        for (field, slot, value) in absent where slots[slot] == nil && !value.isEmpty {
            found[field] = Disagreement(said: nil)
        }
        return found
    }

    /// The date a title carries: the eight digits before its facility.
    static func dateToken(of title: String) -> String? {
        ExportNameCheck.slots(of: title)[.date]
    }

    /// The custom modifiers as the builder writes them — it cleans what was
    /// typed: its content-type field without the type, version, dimension
    /// and frame rate.
    private static func customModifiers(of fields: ISDCFNameModel.Fields, typeField: String) -> String {
        var modifiers = typeField.components(separatedBy: "-")
        modifiers.removeFirst(min(modifiers.count, tokens(fields.contentType).count))
        if fields.versionNumber > 1 || fields.showsVersionOne, modifiers.first == "\(fields.versionNumber)" {
            modifiers.removeFirst()
        }
        if !fields.dimension.isEmpty, modifiers.first == fields.dimension { modifiers.removeFirst() }
        if let rate = fields.frameRate, rate != 24, modifiers.last == "\(rate)" { modifiers.removeLast() }
        return modifiers.joined(separator: "-")
    }

    private static func tokens(_ text: String) -> [String] {
        text.split(separator: "-").map(String.init)
    }
}

extension ExportNameCheck.HelperField {
    /// The field as the naming helper names it.
    var label: String {
        switch self {
        case .title: return String(localized: "Title")
        case .contentType: return String(localized: "Type")
        case .version: return String(localized: "Version")
        case .dimension: return String(localized: "Dimension")
        case .customModifiers: return String(localized: "Custom modifiers")
        case .aspect: return String(localized: "Aspect ratio")
        case .audioLanguage: return String(localized: "Audio")
        case .subtitles: return String(localized: "Subtitles")
        case .captions: return String(localized: "Captions")
        case .territory: return String(localized: "Territory")
        case .rating: return String(localized: "Rating (optional)")
        case .audio: return String(localized: "Audio config")
        case .resolution: return String(localized: "Resolution")
        case .studio: return String(localized: "Studio")
        case .facility: return String(localized: "Facility")
        case .packageType: return String(localized: "Package")
        case .date: return String(localized: "Date")
        }
    }
}

extension ExportNameCheck.EditFailure {
    /// One line: which field cannot be written into this name, and why.
    var explanation: String {
        switch reason {
        case .noPlace:
            return String(localized: "\(field.label) can't be written into this name: it has no place for it.")
        case .uncertain:
            return String(localized: "\(field.label) can't be written into this name: its place there can't be told with certainty.")
        case .notReadBack:
            return String(localized: "\(field.label) can't be written into this name: written there, the name would no longer read as meant.")
        case .readsAsAnotherField(let token):
            return String(localized: "\(field.label) can't be written into this name: “\(token)” reads as a resolution or a sound configuration (2K, 4K, 8K, MOS, or a code starting 10, 20, 51 or 71), so the name would read as having no studio.")
        }
    }
}
