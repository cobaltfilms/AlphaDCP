import SwiftUI
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubDCPNaming
import AlphaDCPKit
import AlphaSubUI

// MARK: - Names as the export writes them
//
// What the operator sees is what is written: a CPL is written under its own
// title, character for character, and the package after its one CPL or, for
// several, after the naming helper's own name, unless it was given one. The
// Export window used to rebuild every CPL's name from the helper's fields at
// export — the first CPL's fields, today's date — so a trailer named as such
// was written as the feature. The panel, the main window's Package row and
// the findings strip all read this one rule (`DCPPackageName.resolve`).

@MainActor
enum ExportNaming {

    /// The package's standard, as the export panel reads it: the first CPL's.
    /// Nil without a CPL, when there is nothing to name.
    static func standard(of project: DCPProject) -> DCPStandard? {
        project.compositions.first?.standard
    }

    /// OV or VF — the helper's choice, but only an OV when there is no
    /// existing package to reference.
    static func packageType(_ naming: ISDCFNameModel, project: DCPProject) -> String {
        guard !project.compositions.isEmpty, project.canBeVersionFile else { return "OV" }
        return naming.packageType
    }

    /// The subtitle half of one CPL's language field.
    static func subtitleDCNC(for composition: DCPComposition, tracks: [Track]) -> String {
        composition.subtitleDCNC { id in
            tracks.first(where: { $0.id == id })?.language.rawValue
        }
    }

    /// What one CPL's subtitles ARE, for checking a name against them: the
    /// language the operator chose for the CPL, else the language of the
    /// subtitle its reels carry, else "XX" — it carries none. Nil when it
    /// carries a subtitle nothing states the language of: nothing to compare.
    ///
    /// Not `subtitleDCNC`: that falls back on the language the CPL's own
    /// title states (`titleLanguage`), which is the claim being checked. An
    /// imported `EN-FR` package whose subtitles were taken off its reels
    /// still read "FR" there, and was written `EN-FR` with none.
    static func subtitleFact(for composition: DCPComposition, tracks: [Track]) -> String? {
        if let language = composition.language, !language.isEmpty { return language.uppercased() }
        func dcnc(_ raw: String?) -> String? {
            guard let raw, !raw.isEmpty else { return nil }
            return ISDCFLanguageTable.dcnc(forBCP47: raw) ?? raw.uppercased()
        }
        var carriesSubtitles = false
        for reel in composition.reels {
            guard let subtitle = reel.subtitle else { continue }
            carriesSubtitles = true
            if let id = subtitle.sourceTrackID,
               let code = dcnc(tracks.first(where: { $0.id == id })?.language.rawValue) { return code }
            if let code = dcnc(subtitle.language) { return code }
        }
        return carriesSubtitles ? nil : ISDCFLanguageTable.noLanguageDCNC
    }

    /// Give a name built from the helper another CPL's subtitle language.
    ///
    /// The helper's language field is one name's: its caption suffix and its
    /// lower-case (burned-in) rule belong to that name's subtitles. Carried
    /// into a name made for another language they named a French CPL
    /// `-CCAP` after an English captioned one, and the subtitle-free CPL
    /// `EN-XX-OCAP`.
    static func setSubtitleLanguage(_ code: String, on builder: inout ISDCFNameBuilder) {
        if builder.subtitleLanguage != code.uppercased() {
            builder.captions = ""
            builder.preservesSubtitleCase = false
            builder.subtitleLanguage = code
        }
    }

    /// Point the helper at the subtitle language a CPL carries, after its
    /// name was read into it — without undoing what the name says of it.
    ///
    /// The field is kept as the name wrote it when it already names that
    /// language (`FR-NL`, a regional code), or when the CPL carries no
    /// subtitle track and the name explains why: a lower-case code is burned
    /// into the picture, a caption suffix is captions. Otherwise the field
    /// is that language, and the case rule and the caption suffix — which
    /// were the other language's — go.
    static func setSubtitleLanguage(_ code: String, on naming: ISDCFNameModel) {
        let codes = naming.subtitleLanguage
            .split(whereSeparator: { $0 == "-" || $0 == "+" }).map(String.init)
        let none = code.uppercased() == ISDCFLanguageTable.noLanguageDCNC
        if none {
            let burnedIn = naming.preservesSubtitleCase && !codes.isEmpty
                && codes.allSatisfy { $0 == $0.lowercased() && $0 != $0.uppercased() }
            if burnedIn || !naming.captions.isEmpty { return }
        } else {
            let base = ExportNameCheck.baseLanguage(ofDCNC: code.uppercased())
            if codes.contains(where: { ExportNameCheck.baseLanguage(ofDCNC: $0.uppercased()) == base }) {
                return
            }
        }
        guard naming.subtitleLanguage != code || naming.preservesSubtitleCase
                || !naming.captions.isEmpty else { return }
        naming.subtitleLanguage = code
        naming.preservesSubtitleCase = false
        naming.captions = ""
    }

    /// The name the Export window writes one CPL under: its title, as it
    /// is. A CPL not named yet ("CPL 2") is not exported
    /// (`ExportWindowRequests.unnamedCompositions`).
    static func cplName(for composition: DCPComposition) -> String {
        composition.title
    }

    /// The name the naming helper builds for one CPL: its fields, the CPL's
    /// own subtitle language.
    static func helperName(for composition: DCPComposition, naming: ISDCFNameModel,
                           standard: DCPStandard, packageType: String,
                           tracks: [Track]) -> String {
        var builder = naming.builder(standard: standard, packageType: packageType,
                                     fallbackTitle: composition.title)
        setSubtitleLanguage(subtitleDCNC(for: composition, tracks: tracks), on: &builder)
        return builder.builtName()
    }

    /// The helper's own name — a package of several CPLs with none stored.
    static func combinedName(naming: ISDCFNameModel, standard: DCPStandard,
                             packageType: String, project: DCPProject) -> String {
        naming.builder(standard: standard, packageType: packageType,
                       fallbackTitle: project.compositions.first?.title ?? "Untitled").builtName()
    }

    /// The package's name, as an export of every CPL would write it.
    static func packageName(project: DCPProject, naming: ISDCFNameModel,
                            tracks: [Track]) -> DCPPackageName.Resolution? {
        guard let standard = standard(of: project) else { return nil }
        let type = packageType(naming, project: project)
        return DCPPackageName.resolve(
            explicit: project.naming.manualOverride,
            cplNames: project.compositions.map(cplName(for:)),
            combined: combinedName(naming: naming, standard: standard,
                                   packageType: type, project: project))
    }

    /// What the Export window does to the helper when it opens: read the
    /// first CPL's name (once per name, never a "CPL 2"), and take the
    /// version and frame rate from the project, which owns them. Done
    /// wherever the package's name is shown, so it is the name the export
    /// will write.
    static func prepare(_ naming: ISDCFNameModel, project: DCPProject) {
        // A territory the first CPL's title has no token for is the one it
        // stores (`seed`); a token it has, certain or not, stays.
        naming.seed(from: project.compositions.first?.title,
                    compositionRate: project.compositions.first?.editRateNum,
                    stored: project.cplMetadata(for: project.compositions.first?.uuid))
        let stored = project.cplMetadata.versionNumber
        if stored > 0, naming.versionNumber != stored { naming.versionNumber = stored }
        if let rate = project.compositions.first?.editRateNum, naming.frameRate != rate {
            naming.frameRate = rate
        }
    }

    /// The ISDCF name proposed in an unnamed CPL's empty title field: what
    /// the naming helper would offer for it, film title included — the
    /// project's name when nothing better is known (#10). Shown, never
    /// written: a name is a statement about the content, and only the
    /// operator makes it.
    ///
    /// The copy of a CPL (`copiedFrom`, the title it was copied from) is
    /// proposed that CPL's own name — its film, kind, aspect, sound,
    /// territory, facility, token for token — in the copy's own subtitle
    /// language and dated today, not the helper's fields, which are the
    /// first CPL's: the copy of a trailer was proposed a feature's name.
    static func proposedName(for composition: DCPComposition, project: DCPProject,
                             naming: ISDCFNameModel, tracks: [Track],
                             copiedFrom source: String? = nil) -> String {
        // What it carries, not what a title it no longer has said.
        let language = subtitleFact(for: composition, tracks: tracks)
            ?? subtitleDCNC(for: composition, tracks: tracks)
        if let source,
           let proposal = ExportNameCheck.proposal(from: source, subtitleLanguage: language) {
            return proposal
        }
        let scratch = ISDCFNameModel()
        scratch.fields = naming.fields
        scratch.prefillTitle(fromProjectName: project.title)
        // What this CPL stores is where its name starts: proposed the
        // helper's INT over a stored BE, the name contradicted the Metadata
        // tab the moment it was accepted.
        scratch.start(from: project.cplMetadata(for: composition.uuid), version: true)
        let standard = standard(of: project) ?? project.standard
        var builder = scratch.builder(standard: standard,
                                      packageType: packageType(naming, project: project),
                                      fallbackTitle: String(localized: "Title"))
        setSubtitleLanguage(language, on: &builder)
        return builder.builtName()
    }
}

// MARK: - A built name as the app writes it

extension ISDCFNameBuilder {
    /// The builder's segments with the empty ones left out. A slot the
    /// fields leave empty — no studio, no facility, no resolution — is
    /// dropped with its underscore: written, `…_20261214__SMPTE_OV` kept an
    /// empty place that no field fills and every reader of the name trips on.
    /// Every name the app builds goes through here: the helper's preview and
    /// Rebuild, the package's combined name, the proposals. A title the
    /// operator wrote is not built: Use changes it token by token
    /// (`NamingUse`), its own empty slots left as they are.
    func builtSegments() -> [ISDCFNameSegment] {
        segments().filter { !$0.value.isEmpty }
    }

    /// `builtSegments` joined with underscores.
    func builtName() -> String {
        builtSegments().map(\.value).joined(separator: "_")
    }
}

// MARK: - The helper's fields as one value

extension ISDCFNameModel {

    /// Every field, so the helper can be put back as it was when it is
    /// cancelled: it edits the one shared model live, and the Export window
    /// names the package from it.
    struct Fields: Equatable {
        var title, contentType, dimension, customModifiers: String
        var versionNumber: Int
        var showsVersionOne: Bool
        var frameRate: Int?
        var aspectRatio, audioLanguage, subtitleLanguage, territory, rating: String
        /// The subtitle code's case as read from a name, and the caption
        /// suffix — the language field's other two parts.
        var preservesSubtitleCase: Bool
        var captions: String
        var audioConfig, resolution, studio, facility: String
        var packageVersion: Int
        var packageType: String
        var seededFrom: String?

        /// These fields, with every field that differs between `opened` and
        /// `accepted` taken from `accepted` — what the operator changed.
        func keeping(changesFrom opened: Fields, to accepted: Fields) -> Fields {
            var result = self
            func take<Value: Equatable>(_ path: WritableKeyPath<Fields, Value>) {
                if opened[keyPath: path] != accepted[keyPath: path] {
                    result[keyPath: path] = accepted[keyPath: path]
                }
            }
            take(\.title); take(\.contentType); take(\.dimension); take(\.customModifiers)
            take(\.versionNumber); take(\.showsVersionOne); take(\.frameRate)
            take(\.aspectRatio); take(\.audioLanguage); take(\.subtitleLanguage)
            take(\.preservesSubtitleCase); take(\.captions)
            take(\.territory); take(\.rating); take(\.audioConfig); take(\.resolution)
            take(\.studio); take(\.facility); take(\.packageVersion); take(\.packageType)
            return result
        }

        /// These fields, with OV or VF (and a VF's number) as `accepted` has
        /// them when the operator changed them: the one choice made while
        /// naming a CPL that is the package's and not that CPL's.
        func keepingPackageType(changesFrom opened: Fields, to accepted: Fields) -> Fields {
            var result = self
            if opened.packageType != accepted.packageType { result.packageType = accepted.packageType }
            if opened.packageVersion != accepted.packageVersion {
                result.packageVersion = accepted.packageVersion
            }
            return result
        }
    }

    var fields: Fields {
        get {
            Fields(title: title, contentType: contentType, dimension: dimension,
                   customModifiers: customModifiers, versionNumber: versionNumber,
                   showsVersionOne: showsVersionOne, frameRate: frameRate,
                   aspectRatio: aspectRatio, audioLanguage: audioLanguage,
                   subtitleLanguage: subtitleLanguage, territory: territory, rating: rating,
                   preservesSubtitleCase: preservesSubtitleCase, captions: captions,
                   audioConfig: audioConfig, resolution: resolution, studio: studio,
                   facility: facility, packageVersion: packageVersion,
                   packageType: packageType, seededFrom: seededFrom)
        }
        set {
            title = newValue.title; contentType = newValue.contentType
            dimension = newValue.dimension; customModifiers = newValue.customModifiers
            versionNumber = newValue.versionNumber; showsVersionOne = newValue.showsVersionOne
            frameRate = newValue.frameRate; aspectRatio = newValue.aspectRatio
            audioLanguage = newValue.audioLanguage; subtitleLanguage = newValue.subtitleLanguage
            territory = newValue.territory; rating = newValue.rating
            preservesSubtitleCase = newValue.preservesSubtitleCase; captions = newValue.captions
            audioConfig = newValue.audioConfig; resolution = newValue.resolution
            studio = newValue.studio; facility = newValue.facility
            packageVersion = newValue.packageVersion; packageType = newValue.packageType
            seededFrom = newValue.seededFrom
        }
    }

    /// Whether the name states the content version (`FTR-1`, `FTR-2`): always
    /// from 2 up, and for 1 only when the operator asks (`showsVersionOne`).
    /// Setting it is the helper's "Write the version in the name".
    var writesVersion: Bool {
        get { versionNumber > 1 || showsVersionOne }
        set { if canChooseToWriteVersion { showsVersionOne = newValue } }
    }

    /// Only version 1 can be left out of the name: from 2 up it is written.
    var canChooseToWriteVersion: Bool { versionNumber <= 1 }

    /// Whether the subtitles are burned into the picture: by the convention,
    /// a subtitle code written in lower case (`EN-fr`). The helper's
    /// "Burned in" switch, over the field's case — the name's one way of
    /// saying it, which `seed` reads back from `ISDCFNameParser.subtitleField`.
    var subtitlesBurnedIn: Bool {
        get {
            guard preservesSubtitleCase, canBurnInSubtitles else { return false }
            return subtitleLanguage == subtitleLanguage.lowercased()
        }
        set {
            guard canBurnInSubtitles else { return }
            subtitleLanguage = newValue ? subtitleLanguage.lowercased() : subtitleLanguage.uppercased()
            if !preservesSubtitleCase { preservesSubtitleCase = true }
        }
    }

    /// Only a subtitle language can be burned in: not `XX`, not nothing.
    var canBurnInSubtitles: Bool {
        let code = subtitleLanguage.trimmingCharacters(in: .whitespaces)
        return code.contains(where: \.isLetter)
            && code.uppercased() != ISDCFLanguageTable.noLanguageDCNC
    }

    /// The caption suffixes the shared builder writes and the shared parser
    /// reads (`ISDCFNameParser.captionSuffixes`), with "none" first.
    static var captionChoices: [String] { [""] + ISDCFNameParser.captionSuffixes }

    /// The subtitle code as the operator typed it in the helper, in the case
    /// typed: the field's help says a lower-case code (`fr`) means burned-in
    /// subtitles, and it was written `EN-FR` all the same.
    func typeSubtitleLanguage(_ typed: String) {
        subtitleLanguage = typed
        if !preservesSubtitleCase { preservesSubtitleCase = true }
    }

    /// What a project stores is where the helper starts: the release
    /// territory (a house default from Settings ▸ Metadata, or an imported
    /// CPL's), and for one CPL its version. Called for a new or opened
    /// project and when the helper opens on a CPL whose title states
    /// neither; a name read afterwards (`seed`) replaces what it states.
    func start(from stored: DCPCPLMetadata, version: Bool = false) {
        if let code = ExportNameCheck.nameTerritory(forStored: stored.releaseTerritory) {
            let name = DCPReleaseTerritory.nameInput(code)
            if territory != name { territory = name }
        }
        if version, stored.versionNumber > 0, versionNumber != stored.versionNumber {
            versionNumber = stored.versionNumber
        }
    }

    /// The film's title from the project's name, when the helper has none
    /// yet (#7) — "A Quiet Sea" becomes "AQuietSea". A title typed in the
    /// helper or read from an existing name is never replaced.
    @discardableResult
    func prefillTitle(fromProjectName name: String) -> Bool {
        guard title.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        let film = DCPPackageName.filmTitle(fromProjectName: name)
        guard !film.isEmpty else { return false }
        title = film
        return true
    }
}

// MARK: - Which name the helper fills

/// The name the naming helper was opened on, and writes its result to.
enum NamingTarget: Hashable {
    /// The package folder's name.
    case package
    /// One CPL's title.
    case composition(UUID)

    /// The id the package-name field's draft registers under with
    /// `PendingEdits` (a CPL's draft uses the CPL's own id).
    static let packageDraftID = UUID()
}

/// The naming helper on screen.
struct NamingRequest: Identifiable {
    let id = UUID()
    let target: NamingTarget
    /// The helper's fields before it opened, put back when it closes.
    let fieldsBefore: ISDCFNameModel.Fields
    /// The fields as it opened, having read the name: what the operator
    /// changed from these is theirs, and stays (`Fields.keeping`).
    let fieldsOpened: ISDCFNameModel.Fields
    /// The name it opened on, as written: Use changes only the fields the
    /// operator changed in it (`NamingUse`). Nil for a CPL or package with
    /// no name of its own yet.
    var titleOpened: String? = nil
}

/// What the naming helper's sheet says it is naming, and its button.
enum NamingSheetPurpose {
    case composition(title: String)
    case package

    var heading: String {
        switch self {
        case .composition(let title):
            let cplName = DCPPackageName.isUnnamedCPLTitle(title)
                ? String(localized: "not named yet") : title
            return String(localized: "Naming the CPL “\(cplName)”")
        case .package:
            return String(localized: "Naming the package folder")
        }
    }

    var useLabel: String {
        switch self {
        case .composition: return String(localized: "Use for the CPL")
        case .package: return String(localized: "Use for the Package")
        }
    }

    var useHelp: String {
        switch self {
        case .composition:
            return String(localized: "Write this name into the CPL's title. Undo (⌘Z) puts the previous one back.")
        case .package:
            return String(localized: "Give the package folder this name. Undo (⌘Z) puts the previous one back.")
        }
    }
}

// MARK: - Placeholders that cannot pass for a value

/// The one look of a placeholder wherever a name is composed — the naming
/// helper's fields, the Package row, a CPL's title field: what an empty
/// field would hold, or the name proposed for it, never what it holds.
///
/// The system's prompt colour sat close enough to entered text that an
/// empty Rating showing "12" was read as a rating of 12, which the name did
/// not carry. Dimmer than the secondary text around it, still legible. Not
/// italic: nothing else in the app is, and a prompt's italic is not drawn by
/// the text field on macOS 14 anyway.
enum NamingPlaceholder {
    static let style = AnyShapeStyle(HierarchicalShapeStyle.secondary.opacity(0.5))

    static func text(_ placeholder: String) -> Text {
        Text(verbatim: placeholder).foregroundStyle(style)
    }
}

/// A labelled text field of the naming helper, with its explanation on the
/// label (as `HelpTextField`) and its placeholder in `NamingPlaceholder`'s
/// style.
struct NamingTextField: View {
    let title: String
    @Binding var text: String
    var placeholder: String? = nil
    var help: String? = nil

    var body: some View {
        LabeledContent {
            TextField(title, text: $text, prompt: placeholder.map(NamingPlaceholder.text))
                .labelsHidden()
                .multilineTextAlignment(.trailing)
        } label: {
            FieldLabel(title, help: help)
        }
    }
}

// MARK: - OV or VF, as a switch that fits beside its label

/// The package type as a two-segment switch reading `OV` | `VF` — the codes
/// the name writes, the same in every language. Spelled out ("Version File
/// (VF)", "Original Version (OV)") it was too wide to sit beside its label in
/// a narrow column and dropped underneath it. What each code means is in the
/// tooltip.
///
/// A project whose picture and sound are all linked media has no package to
/// reference: the switch shows OV and cannot be changed.
struct PackageTypeSwitch: View {
    @Binding var selection: String
    var allowsVersionFile: Bool = true

    /// The two segments, in the order they are drawn.
    static let codes = ["OV", "VF"]

    var body: some View {
        Picker(String(localized: "Package"), selection: Binding(
            get: { allowsVersionFile ? selection : "OV" },
            set: { if allowsVersionFile { selection = $0 } })) {
            ForEach(Self.codes, id: \.self) { code in
                Text(verbatim: code).tag(code)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .disabled(!allowsVersionFile)
        .help(allowsVersionFile
              ? String(localized: "OV, Original Version: a self-contained package with its picture and sound. VF, Version File: references an existing package's picture and sound.")
              : String(localized: "A Version File references an existing DCP's picture and sound. This project's come from linked media, so it can only be an Original Version."))
        .accessibilityLabel(Text("Package"))
    }
}

// MARK: - The helper's button, beside the name it fills

/// The tag that opens the naming helper on the field beside it — the CPL's
/// title, the package's name (#8). A tag, as the toolbar's was: it names
/// the thing.
struct NamingHelperButton: View {
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "tag")
                .font(.system(size: 11, weight: .medium))
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .help(help)
        .accessibilityLabel(Text("Naming Helper…"))
    }
}
