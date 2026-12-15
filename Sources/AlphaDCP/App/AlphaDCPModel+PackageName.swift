import SwiftUI
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPNaming
import AlphaDCPKit

// MARK: - AlphaDCPModel: the package's name and the naming helper
//
// The package's name is shown and set in the main window (the Package row at
// the top of the Compositions outline), and the naming helper opens from the
// name it fills — a CPL's title or the package's name — and writes its result
// there (#8, #10, cobaltfilms/AlphaSub#16, #39). Nothing was written before: the helper copied
// its name to the clipboard, to be pasted into a field the operator had to
// find again.

extension AlphaDCPModel {

    /// The project's subtitle tracks, which give each CPL's language field.
    var namingTracks: [Track] { document?.subtitleDocument.tracks ?? [] }

    /// The package's name as an export of every CPL would write it, and
    /// where it comes from. Nil without a project or a CPL.
    var packageName: DCPPackageName.Resolution? {
        guard let project = store?.project else { return nil }
        return ExportNaming.packageName(project: project, naming: naming, tracks: namingTracks)
    }

    /// The helper read as the Export window reads it, so the name shown is
    /// the name written. Called by the Package row whenever what it depends
    /// on changes.
    func prepareNamingForExport() {
        guard let project = store?.project else { return }
        ExportNaming.prepare(naming, project: project)
    }

    // MARK: The package's name

    /// What the Package row's field holds: the name stored for the package
    /// as typed — a space before the next word included — else the name it
    /// is given.
    var packageNameFieldText: String? {
        guard let shown = packageName else { return nil }
        if shown.origin == .explicit, let raw = store?.project.naming.manualOverride {
            return raw
        }
        return shown.name
    }

    /// The package's name typed in the main window. One undo step; nothing
    /// when it changes nothing. Typing the name it already follows keeps it
    /// following.
    ///
    /// `final` is false while the operator is still typing (the field writes
    /// after a pause): nothing is trimmed then, or the space typed before the
    /// next word went as soon as the field wrote. `finishPackageName` trims
    /// when the typing ends.
    func setPackageName(_ typed: String, final: Bool = true) {
        guard let store, let shown = packageName else { return }
        var name = final ? DCPPackageName.cleanedFolderName(typed)
                         : DCPPackageName.folderNameBeingTyped(typed)
        if shown.origin == .followsCPL, DCPPackageName.explicitName(name) == shown.name { name = nil }
        guard name != store.project.naming.manualOverride else { return }
        store.snapshotForUndo()
        store.setPackageName(name)
        markDirty()
    }

    /// The typing in the Package row ended: the stored name loses the spaces
    /// around it. Part of the edit that typed them, so no undo step of its own.
    func finishPackageName() {
        guard let store, let raw = store.project.naming.manualOverride else { return }
        let trimmed = DCPPackageName.explicitName(raw)
        guard trimmed != raw else { return }
        store.setPackageName(trimmed)
        markDirty()
    }

    /// "Use the CPL's name": a package of one CPL goes back to following it.
    func followCPLName() {
        guard let store, store.project.naming.manualOverride != nil else { return }
        commitPendingEdits()
        store.snapshotForUndo()
        store.setPackageName(nil)
        markDirty()
    }

    // MARK: The naming helper

    /// Whether the naming helper can be put up now. It is a sheet on the main
    /// window, and a sheet asked for while another is up (Export, New Project,
    /// an import's questions) never appears — while opening it had already
    /// reseeded the helper's fields, which the Export window writes from.
    var canOpenNamingHelper: Bool {
        guard let project = store?.project, !project.compositions.isEmpty else { return false }
        return namingRequest == nil && !showingExport && !showingNewProject
            && !showingAudioImport && !showingVideoToDCP && subtitleFormattingRequest == nil
    }

    /// Open the naming helper on one name.
    ///
    /// Drafts are written first, so the helper reads the title as typed. It
    /// reads that name's fields; a CPL that has none ("CPL 2") gets the
    /// package's fields and its own subtitle language. A helper with no film
    /// title yet takes the project's name (#7). Nothing at all when the
    /// helper cannot be shown (`canOpenNamingHelper`).
    func openNamingHelper(for target: NamingTarget) {
        guard canOpenNamingHelper, let project = store?.project,
              exists(target, in: project) else { return }
        commitPendingEdits()
        guard let project = store?.project else { return }
        let before = naming.fields
        let shown = packageName
        ExportNaming.prepare(naming, project: project)
        let tracks = namingTracks
        switch target {
        case .composition(let id):
            guard let composition = project.composition(id) else { return }
            // Always this CPL's own title, read now: the helper remembers
            // which name it last read and skips one it believes it holds,
            // while its fields may since have been another CPL's.
            naming.seededFrom = nil
            let stored = project.cplMetadata(for: id)
            naming.seed(from: composition.title, compositionRate: composition.editRateNum, stored: stored)
            // A CPL not named yet reads no name: its stored territory still
            // starts the field, over the package's.
            if DCPPackageName.isUnnamedCPLTitle(composition.title) { naming.start(from: stored) }
            // This CPL's rate, not the first one's that `prepare` set.
            if naming.frameRate != composition.editRateNum { naming.frameRate = composition.editRateNum }
            // What it carries, not what a title it may no longer deserve says.
            ExportNaming.setSubtitleLanguage(
                ExportNaming.subtitleFact(for: composition, tracks: tracks)
                    ?? ExportNaming.subtitleDCNC(for: composition, tracks: tracks),
                on: naming)
            // What its title does not state starts from what it stores: the
            // helper showed INT and version 1 over a stored BE and 3, and
            // its name then said one thing and the Metadata tab another.
            // (The territory: `seed`, from a title with no territory token.)
            let parsed = ISDCFNameParser.parse(composition.title)
            if parsed.contentType == nil || parsed.versionNumber == nil, stored.versionNumber > 0,
               naming.versionNumber != stored.versionNumber {
                naming.versionNumber = stored.versionNumber
            }
        case .package:
            if shown?.origin == .explicit, let name = shown?.name {
                naming.seed(from: name, compositionRate: project.compositions.first?.editRateNum,
                            stored: project.cplMetadata)
            }
            // The language the Export window's own Naming Helper… gives the
            // package: the first CPL's.
            ExportNaming.setSubtitleLanguage(
                ExportNaming.subtitleDCNC(for: project.compositions[0], tracks: tracks), on: naming)
        }
        naming.prefillTitle(fromProjectName: project.title)
        let titleOpened: String?
        switch target {
        case .composition(let id): titleOpened = project.composition(id)?.title
        case .package: titleOpened = shown?.origin == .explicit ? shown?.name : nil
        }
        namingRequest = NamingRequest(target: target, fieldsBefore: before,
                                      fieldsOpened: naming.fields, titleOpened: titleOpened)
    }

    /// What the Export window checks `request`'s name against — the CPL's
    /// stored metadata and what it carries (`ExportWindowRequests.facts`) —
    /// for the helper's rows (`NamingUse.disagreements`). Read from the
    /// project as it is now, each time the rows are drawn: a snapshot taken
    /// at opening kept a row, and its "Write …", for a version or territory
    /// changed since in the Metadata tab. Nil for the package's name.
    func nameFacts(for request: NamingRequest) -> ExportNameFacts? {
        guard case .composition(let id) = request.target, let project = store?.project,
              let composition = project.composition(id) else { return nil }
        return ExportWindowRequests.facts(
            for: composition, in: project, tracks: namingTracks,
            packageType: ExportNaming.packageType(naming, project: project),
            standard: ExportNaming.standard(of: project), channels: nil)
    }

    private func exists(_ target: NamingTarget, in project: DCPProject) -> Bool {
        switch target {
        case .package: return true
        case .composition(let id): return project.composition(id) != nil
        }
    }

    /// The menu's Naming Helper… (⇧⌘N): the name the cursor is in, else the
    /// selected CPL's, else the package's. A name whose field is gone, or
    /// whose CPL was deleted, is not used.
    func openNamingHelperForCommand() {
        guard canOpenNamingHelper, let project = store?.project else { return }
        if let target = focusedNamingTarget, exists(target, in: project) {
            openNamingHelper(for: target)
        } else if let id = selectedComposition?.uuid, project.composition(id) != nil {
            focusedNamingTarget = nil
            openNamingHelper(for: .composition(id))
        } else {
            focusedNamingTarget = nil
            openNamingHelper(for: .package)
        }
    }

    /// The helper's name, written to the name it was opened on. One undo
    /// step. A title field showing that CPL replaces its draft with it
    /// (`TitleDraft.projectTitleChanged`).
    ///
    /// For a CPL, what the name states that the CPL also stores elsewhere
    /// goes there in the same step — its ContentKind, ST 429-16
    /// VersionNumber and release territory — or the next export read the old
    /// values back into the name (`ExportNaming.prepare`) and wrote `FTR-2`
    /// as `FTR`, version 1.
    ///
    /// The helper is then put back as it was before it read the name it
    /// opened on — it named one thing, and the package's computed name and
    /// the names proposed for CPLs not named yet are built from it:
    ///
    /// - OV or VF stays as chosen: it is the package's, and the export reads
    ///   it from the helper. Putting it back wrote a name chosen as `_VF`
    ///   as an OV.
    /// - A CPL's other fields are that CPL's, and they are in its title now.
    ///   Kept in the helper, CPL 2's kind, aspect and modifiers became the
    ///   folder's and were shown again when the helper opened on CPL 1.
    /// - Naming the package keeps every field changed: those are the
    ///   package's.
    ///
    /// The helper then reads the first CPL's title again (`prepare`), and it
    /// has to: it is marked as holding no name, because the fields it was
    /// seeded with may be the ones just replaced.
    func useNamingResult(_ name: String, for request: NamingRequest) {
        namingRequest = nil
        commitPendingEdits()
        let accepted = naming.fields
        defer {
            var fields: ISDCFNameModel.Fields
            switch request.target {
            case .composition:
                fields = request.fieldsBefore.keepingPackageType(changesFrom: request.fieldsOpened,
                                                                 to: accepted)
            case .package:
                fields = request.fieldsBefore.keeping(changesFrom: request.fieldsOpened,
                                                      to: accepted)
            }
            fields.seededFrom = nil
            naming.fields = fields
            prepareNamingForExport()
        }
        guard let store else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        switch request.target {
        case .composition(let id):
            // The title is written as built. Of what it states, only what
            // the operator changed in the helper is stored with the CPL: a
            // kind, version or territory left as the helper opened is not
            // written over what the Metadata tab holds.
            // Read from the name accepted rather than from the fields: the
            // name can be typed over in the helper too.
            let opened = request.fieldsOpened
            let parsed = ISDCFNameParser.parse(trimmed)
            var touched: Set<StatedField> = []
            if let type = parsed.contentType, type.uppercased() != opened.contentType.uppercased() {
                touched.insert(.kind)
            }
            if (parsed.versionNumber ?? 1) != opened.versionNumber { touched.insert(.version) }
            if let stated = ExportNameCheck.certainTerritory(of: trimmed),
               DCPReleaseTerritory.parse(stated)?.isdcf != DCPReleaseTerritory.parse(opened.territory)?.isdcf {
                touched.insert(.territory)
            }
            // A studio or facility the operator changed to a preset's code
            // fills the CPL's Distributor or Facility with what the preset
            // stands for — in the same undo step, and only then.
            let filled = Self.presetMetadata(opened: opened, accepted: trimmed,
                                             studios: namingPresets.presets(.studio),
                                             facilities: namingPresets.presets(.facility))
            guard nameCompositions([id: trimmed], storing: touched, also: filled.apply) else { return }
        case .package:
            // The name the package already follows is not a name of its own.
            let following = packageName
            let value: String? = (following?.origin == .followsCPL && following?.name == trimmed)
                ? nil : DCPPackageName.cleanedFolderName(trimmed)
            guard value != DCPPackageName.explicitName(store.project.naming.manualOverride) else { return }
            store.snapshotForUndo()
            store.setPackageName(value)
        }
        markDirty()
    }

    /// What a title states that a CPL stores elsewhere.
    enum StatedField: CaseIterable { case kind, version, territory }

    /// The CPL metadata a naming preset fills: the studio preset's
    /// description as the Distributor, the facility preset's as the
    /// Facility. Nil leaves the field as it is.
    struct PresetMetadata: Equatable {
        var distributor: String?
        var facility: String?

        func apply(_ metadata: inout DCPCPLMetadata) {
            if let distributor { metadata.distributor = distributor }
            if let facility { metadata.facility = facility }
        }

        /// Only what would change `stored`: what the helper says before Use.
        func changing(_ stored: DCPCPLMetadata) -> PresetMetadata {
            PresetMetadata(distributor: distributor.flatMap { $0 == stored.distributor ? nil : $0 },
                           facility: facility.flatMap { $0 == stored.facility ? nil : $0 })
        }
    }

    /// What the accepted name's studio and facility fill in through the
    /// presets: only a field whose code the operator changed in the helper
    /// (the name's token differs from the one it opened with) and whose new
    /// code is a preset's with a description. A code typed that is no
    /// preset's, or a preset with no description, fills nothing.
    static func presetMetadata(opened: ISDCFNameModel.Fields, accepted name: String,
                               studios: [NamingPreset], facilities: [NamingPreset]) -> PresetMetadata {
        let parsed = ISDCFNameParser.parse(name)
        func fill(_ stated: String?, was: String, from presets: [NamingPreset]) -> String? {
            guard let stated, NamingPresets.key(stated) != NamingPresets.key(was),
                  let preset = NamingPresets.preset(stated, in: presets),
                  !preset.description.isEmpty else { return nil }
            return preset.description
        }
        return PresetMetadata(distributor: fill(parsed.studio, was: opened.studio, from: studios),
                              facility: fill(parsed.facility, was: opened.facility, from: facilities))
    }

    private typealias Naming = (id: UUID, title: String, metadata: DCPCPLMetadata?)

    /// What `new` states that `old` did not state the same way: the fields a
    /// rename is about. A corrected name differs from the one it corrects in
    /// the tokens corrected, and only what those state is stored with it —
    /// `…_FTR-2_F_EN-XX_INT_…` corrected to `EN-DE` is not a statement about
    /// the version or the territory, and stored a version of 2 and `001`
    /// over the 3 and the FR the Metadata tab held.
    ///
    /// A name given to a CPL that had none ("CPL 2", free text) states all
    /// of its fields for the first time.
    static func statedFields(changedFrom old: String, to new: String) -> Set<StatedField> {
        let after = ISDCFNameParser.parse(new)
        guard let type = after.contentType else { return [] }
        let before = ISDCFNameParser.parse(old)
        guard before.contentType != nil else { return Set(StatedField.allCases) }
        var changed: Set<StatedField> = []
        if before.contentType?.uppercased() != type.uppercased() { changed.insert(.kind) }
        if let version = after.versionNumber, version != before.versionNumber { changed.insert(.version) }
        if let stated = ExportNameCheck.certainTerritory(of: new),
           DCPReleaseTerritory.parse(stated)?.isdcf
            != ExportNameCheck.certainTerritory(of: old).flatMap({ DCPReleaseTerritory.parse($0)?.isdcf }) {
            changed.insert(.territory)
        }
        return changed
    }

    /// What naming these CPLs changes: each title, and the metadata it
    /// states where that differs from what is stored. `storing` nil: what
    /// each new title states otherwise than the title it replaces
    /// (`statedFields(changedFrom:to:)`).
    private func namings(_ titles: [UUID: String], storing: Set<StatedField>?,
                         also: ((inout DCPCPLMetadata) -> Void)? = nil) -> [Naming] {
        guard let store else { return [] }
        var changes: [Naming] = []
        for (id, raw) in titles {
            let title = DCPPackageName.flattenedTitle(raw)
            guard !title.isEmpty, let composition = store.project.composition(id) else { continue }
            let before = store.project.cplMetadata(for: id)
            var after = statedMetadata(of: id, title: title,
                                       storing: storing ?? Self.statedFields(changedFrom: composition.title,
                                                                             to: title))
            also?(&after)
            guard composition.title != title || after != before else { continue }
            changes.append((id, title, after == before ? nil : after))
        }
        return changes
    }

    private func apply(_ changes: [Naming], to store: DCPProjectStore) {
        for change in changes {
            store.setCompositionTitle(change.title, of: change.id)
            if let metadata = change.metadata { store.updateCPLMetadata(for: change.id) { $0 = metadata } }
        }
    }

    /// Name CPLs — each title and, of what it states that the CPL stores
    /// elsewhere, the fields in `storing` (nil: the ones the rename changes)
    /// — in one undo step. False when that changes nothing.
    private func nameCompositions(_ titles: [UUID: String], storing: Set<StatedField>?,
                                  also: ((inout DCPCPLMetadata) -> Void)? = nil) -> Bool {
        guard let store else { return false }
        let changes = namings(titles, storing: storing, also: also)
        guard !changes.isEmpty else { return false }
        store.snapshotForUndo()
        apply(changes, to: store)
        return true
    }

    /// The project as it would be once these CPLs are named (`useNames`),
    /// the project itself untouched: what Update DCP writes into the package
    /// before it renames anything here.
    func projectNamed(_ titles: [UUID: String]) -> DCPProject? {
        guard let store else { return nil }
        let scratch = DCPProjectStore(project: store.project)
        apply(namings(titles, storing: nil), to: scratch)
        return scratch.project
    }

    /// A CPL's metadata once it is titled `title` (`metadata(statedBy:)`).
    private func statedMetadata(of id: UUID, title: String,
                                storing: Set<StatedField>) -> DCPCPLMetadata {
        guard let project = store?.project else { return DCPCPLMetadata() }
        let hadOwnEntry = project.compositionMetadata?[id] != nil
        return Self.metadata(project.cplMetadata(for: id), statedBy: title, storing: storing,
                             startsOwnEntry: project.hasOwnMetadataSlot(id) && !hadOwnEntry)
    }

    /// CPL titles written together — the Export window's Update Names, Update
    /// DCP's — in one undo step.
    ///
    /// With each title, only what it states otherwise than the title it
    /// replaces is stored: a correction changes the tokens it corrects and
    /// the fields those state, and a notice's correction, which moves the
    /// name to the Metadata tab's value, changes the name alone. Every other
    /// stored value stays what the Metadata tab holds.
    func useNames(_ titles: [UUID: String]) {
        commitPendingEdits()
        guard nameCompositions(titles, storing: nil) else { return }
        markDirty()
    }

    /// The Export window's one action for a CPL not named yet: the name
    /// proposed in its title field becomes its title. Only on that click —
    /// nothing is ever named without the operator — and one undo step.
    func useProposedName(for id: UUID) {
        commitPendingEdits()
        guard let composition = store?.project.composition(id),
              DCPPackageName.isUnnamedCPLTitle(composition.title) else { return }
        let proposed = proposedName(for: composition)
        guard !proposed.isEmpty else { return }
        useNames([id: proposed])
    }

    /// A title typed in a CPL's field was just written (in its own undo
    /// step) over `old`: the kind, version and territory it states
    /// otherwise than `old` did follow into the CPL's metadata in that same
    /// step — `FTR-3` typed over `FTR-2` is never written over version 2.
    /// What the typing left as it was is not a new statement, and the
    /// Metadata tab keeps its value (`statedFields(changedFrom:to:)`): the
    /// language retyped in `…_FTR-2_F_EN-XX_INT_…` stored 2 and `001` over
    /// a version of 3 and a territory of FR. A free-text title states
    /// nothing and changes nothing.
    func titleCommitted(_ id: UUID, replacing old: String) {
        guard let store, let title = store.project.composition(id)?.title else { return }
        let before = store.project.cplMetadata(for: id)
        let after = statedMetadata(of: id, title: title,
                                   storing: Self.statedFields(changedFrom: old, to: title))
        guard after != before else { return }
        store.updateCPLMetadata(for: id) { $0 = after }
        markDirty()
    }

    /// A CPL's metadata once it is named `name`: the kind, version and
    /// territory the name states. A CPL's first entry of its own is started
    /// from the first CPL's metadata (`updateCPLMetadata`); its version label
    /// is not inherited — empty means its own name.
    ///
    /// Only what the name itself states, and for the territory only what is
    /// certainly one: the naming helper's territory is not the name's (a name
    /// with none took whatever the helper held), and a field read as a
    /// territory is stored only beside a language field and when it is a
    /// territory code — `FR-FR-OCAP` read as territory FR wrote
    /// ReleaseTerritory FR into a CPL made for Belgium. A stored territory
    /// that is already the name's (`001` under `INT`, `GB` under `UK`) is
    /// left as it is written; a new one is stored as the CPL writes it.
    ///
    /// A name that states no version leaves the stored one alone: retyping
    /// a title without `-3` reset a VersionNumber of 3 to 1, and nothing
    /// said so.
    static func metadata(_ metadata: DCPCPLMetadata, statedBy name: String,
                         storing: Set<StatedField> = Set(StatedField.allCases),
                         startsOwnEntry: Bool) -> DCPCPLMetadata {
        var result = metadata
        let parsed = ISDCFNameParser.parse(name)
        // A name that is not in ISDCF form states none of them.
        guard let type = parsed.contentType else { return result }
        if storing.contains(.kind), let kind = DCPExportPlanner.contentKind(forDCNCType: type) {
            result.contentKind = kind
        }
        if storing.contains(.version), let version = parsed.versionNumber {
            result.versionNumber = version
        }
        if storing.contains(.territory), let stated = ExportNameCheck.certainTerritory(of: name),
           DCPReleaseTerritory.parse(stated)?.isdcf != DCPReleaseTerritory.parse(result.releaseTerritory)?.isdcf {
            result.releaseTerritory = DCPReleaseTerritory.cplCode(fromName: stated)
        }
        if startsOwnEntry { result.contentVersionLabel = nil }
        return result
    }

    /// Cancel: the helper's fields go back to what they were, so the name the
    /// Export window would write is unchanged.
    func cancelNaming(_ request: NamingRequest) {
        naming.fields = request.fieldsBefore
        namingRequest = nil
    }

    /// The ISDCF name proposed for an unnamed CPL — see
    /// `ExportNaming.proposedName`.
    func proposedName(for composition: DCPComposition) -> String {
        guard let project = store?.project else { return "" }
        return ExportNaming.proposedName(for: composition, project: project,
                                         naming: naming, tracks: namingTracks,
                                         copiedFrom: copiedCPLTitles[composition.uuid])
    }

    /// A name field gained or lost the cursor.
    func noteNamingFocus(_ target: NamingTarget, focused: Bool) {
        if focused {
            focusedNamingTarget = target
        } else if focusedNamingTarget == target {
            focusedNamingTarget = nil
        }
    }
}
