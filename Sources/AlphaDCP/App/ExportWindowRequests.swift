import Foundation
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubDCPNaming
import AlphaSubLanguage
import AlphaDCPKit

// MARK: - What the Export window writes
//
// The names, kinds and ST 429-16 metadata of the packages the Export window
// queues, worked out from the project, the naming helper and the window's own
// choices. They were worked out inside the window's export action, between an
// open panel and the render queue, so nothing could say what a package would
// be called without exporting it — and no test could look at it. The window
// lists, gates and exports from this one value.
//
// What the operator sees is what is written. A CPL is written under its own
// title, character for character, and everything else it states — its
// ContentKind, version, territory, active area — is that CPL's: its own
// stored metadata, and what its own name says where nothing is stored. The
// naming helper's shared fields name only what has no title of its own: the
// folder of several CPLs, the "XX" CPL, the track-based export's CPLs.
//
// Only what a package IS here: its folder, its CPLs' names and identities.
// How it is written — fonts, signer, encryption, layout, sound labelling — is
// added by the window to the requests this returns.

@MainActor
struct ExportWindowRequests {
    let project: DCPProject
    /// The naming helper, read as the window reads it.
    let naming: ISDCFNameModel
    /// The project's subtitle tracks.
    let tracks: [Track]
    let standard: DCPStandard
    /// OV or VF, as the window will write it (`effectivePackageType`).
    let packageType: String
    /// The CPLs ticked for this export, in order.
    var exportedCompositions: [DCPComposition]
    /// Ticked tracks still offered, sorted — the track-based export.
    var selectedTracks: [Int] = []
    /// Names typed over the generated ones in the track-based export.
    var cplNameOverrides: [UUID: String] = [:]
    /// The reel editor holds an authored subtitle assignment.
    var compositionDrivenSubtitles: Bool
    var includeSubtitleFreeCPL = false
    var separateVFPerTrack = false
    /// A composition's sound track file's channel count, read from the file
    /// — the fact a name's audio field is checked against. Nil: not known.
    var essenceChannels: (DCPComposition) -> Int? = { _ in nil }
    /// The title each copied CPL was copied from, while it is not named yet
    /// (`AlphaDCPModel.copiedCPLTitles`): its proposed name is built from it.
    var copiedTitles: [UUID: String] = [:]

    /// The key of the "XX" CPL's name in `cplNameOverrides`.
    static let subtitleFreeKey = UUID()

    /// The compositions a subtitle track belongs to: those with a reel that
    /// plays it, the one it was read out of on import, the one it is bound
    /// to. Empty for a track that only sits in the Assets.
    nonisolated static func owners(of trackID: UUID, in project: DCPProject) -> Set<UUID> {
        var owners = Set(project.compositions
            .filter { $0.reels.contains { $0.subtitle?.sourceTrackID == trackID } }
            .map(\.uuid))
        if let source = project.subtitleSource(trackID) {
            if let id = source.compositionID { owners.insert(id) }
            if let id = source.binding.compositionID { owners.insert(id) }
        }
        return owners
    }

    /// The first composition — the imported or assembled one the panel calls
    /// `dcpComposition`.
    var composition: DCPComposition? { project.compositions.first }

    /// Whose Issuer the package states: the first CPL exported, else (an
    /// export from tracks) the first composition.
    var issuerComposition: DCPComposition? {
        (compositionDriven ? exportedCompositions.first : nil) ?? composition
    }

    /// One CPL per composition: the reel editor's assignments, or the
    /// re-export of an imported package with nothing ticked.
    var compositionDriven: Bool {
        compositionDrivenSubtitles || (selectedTracks.isEmpty && composition != nil)
    }

    /// True when the reel editor holds an authored subtitle assignment in
    /// any composition: the export then writes one CPL per composition from
    /// those assignments.
    static func hasReelEditorSubtitles(in project: DCPProject) -> Bool {
        project.compositions.contains { comp in
            comp.reels.contains { $0.subtitle?.isReelEditorSubtitle == true }
        }
    }

    /// One VF per ticked track, a package each.
    var perTrackVF: Bool {
        !compositionDriven && packageType == "VF" && separateVFPerTrack && selectedTracks.count > 1
    }

    // MARK: Names

    private var fallbackTitle: String { composition?.title ?? "Untitled" }

    /// The helper's own name: the package's, for several CPLs with none set.
    var isdcfName: String {
        naming.builder(standard: standard, packageType: packageType,
                       fallbackTitle: fallbackTitle).builtName()
    }

    /// The same with a version file number, for the one-VF-per-track export.
    ///
    /// The number belongs INSIDE the DCNC name's package-type field — `…_VF-2`
    /// — not bolted onto the end of a finished name.
    func isdcfName(packageVersion: Int) -> String {
        var builder = naming.builder(standard: standard, packageType: packageType,
                                     fallbackTitle: fallbackTitle)
        builder.packageVersion = packageVersion
        return builder.builtName()
    }

    /// The name one composition's CPL is written under: its title.
    func cplName(for composition: DCPComposition) -> String {
        ExportNaming.cplName(for: composition)
    }


    /// A track-based CPL's generated name: the helper's, in the track's language.
    func cplName(for track: Track) -> String {
        var builder = naming.builder(standard: standard, packageType: packageType,
                                     fallbackTitle: fallbackTitle)
        ExportNaming.setSubtitleLanguage(Self.dcncLanguage(for: track), on: &builder)
        return builder.builtName()
    }

    /// A track-based CPL's name as written: the one typed over it, if any.
    func resolvedCPLName(for track: Track) -> String {
        if let override = cplNameOverrides[track.id],
           !override.trimmingCharacters(in: .whitespaces).isEmpty {
            return override.trimmingCharacters(in: .whitespaces)
        }
        return cplName(for: track)
    }

    /// The subtitle-free "XX" CPL's name: the one typed or corrected over
    /// it, else the helper's.
    var subtitleFreeCPLName: String {
        if let override = cplNameOverrides[Self.subtitleFreeKey],
           !override.trimmingCharacters(in: .whitespaces).isEmpty {
            return override.trimmingCharacters(in: .whitespaces)
        }
        var builder = naming.builder(standard: standard, packageType: packageType,
                                     fallbackTitle: fallbackTitle)
        ExportNaming.setSubtitleLanguage("XX", on: &builder)
        return builder.builtName()
    }

    static func dcncLanguage(for track: Track) -> String {
        let raw = track.language.rawValue
        if let dcnc = ISDCFLanguageTable.dcnc(forBCP47: raw) { return dcnc }
        return raw.isEmpty ? "XX" : String(raw.prefix(2)).uppercased()
    }

    /// The folder for these CPLs — `DCPPackageName.resolve`, the rule the
    /// main window's Package row shows.
    func packageFolderName(cplNames: [String]) -> String {
        DCPPackageName.resolve(explicit: project.naming.manualOverride,
                               cplNames: cplNames, combined: isdcfName).name
    }

    /// The CPL names this export writes, in order, the "XX" one included.
    var plannedCPLNames: [String] {
        var names: [String]
        if compositionDriven {
            names = exportedCompositions.map(cplName(for:))
        } else {
            names = selectedTracks.filter(tracks.indices.contains)
                .map { resolvedCPLName(for: tracks[$0]) }
        }
        if let free = subtitleFreeName { names.append(free) }
        return names
    }

    /// The folder this export writes, when it writes one.
    var plannedPackageFolderName: String? {
        perTrackVF ? nil : packageFolderName(cplNames: plannedCPLNames)
    }

    private var subtitleFreeName: String? {
        includeSubtitleFreeCPL && packageType == "OV" && composition != nil
            ? subtitleFreeCPLName : nil
    }

    // MARK: Names against this export

    /// Which name a check is about.
    enum NameTarget: Hashable {
        case composition(UUID)
        case track(UUID)
        case subtitleFree
    }

    /// One name the export would write that is not named yet, contradicts
    /// this export, or is not dated today.
    struct NameIssue: Identifiable, Equatable {
        var target: NameTarget
        var id: NameTarget { target }
        var current: String
        /// The name proposed in its place: for a contradiction, the title
        /// with the disputed tokens replaced and its date as it stands.
        var corrected: String
        /// The same dated today — what is written when the operator ticks
        /// the date.
        var correctedDatedToday: String
        /// What contradicts a fact of this export: the export waits.
        var fields: [ExportNameCheck.Field] = []
        /// What is said and never refused — the files say otherwise (raster,
        /// channel count, frame rate), the Metadata tab holds another value,
        /// or the name states subtitles over no subtitle track — each with a
        /// correction of the name the operator may tick.
        var notices: [ExportNameCheck.Notice] = []
        var unnamed = false
        var dateIsNotToday = false
        /// The check this row came from, for the name the operator asks for.
        var check: ExportNameCheck?
        var contradicts: Bool { !fields.isEmpty }
        /// The export waits for it.
        var blocks: Bool { unnamed || contradicts }

        init(target: NameTarget, current: String, corrected: String,
             correctedDatedToday: String? = nil, fields: [ExportNameCheck.Field] = [],
             unnamed: Bool = false, dateIsNotToday: Bool = false) {
            self.target = target
            self.current = current
            self.corrected = corrected
            self.correctedDatedToday = correctedDatedToday ?? corrected
            self.fields = fields
            self.unnamed = unnamed
            self.dateIsNotToday = dateIsNotToday
        }

        init(target: NameTarget, check: ExportNameCheck) {
            self.init(target: target, current: check.current, corrected: check.corrected,
                      correctedDatedToday: check.correctedDatedToday, fields: check.fields,
                      dateIsNotToday: check.dateIsNotToday)
            notices = check.notices
            self.check = check
        }

        /// The name to write for this row: the refused tokens corrected, the
        /// notices' corrections the operator ticked, and today's date when
        /// that was ticked.
        func proposed(datedToday: Bool, applying: Set<ExportNameCheck.Field> = []) -> String {
            if let check { return check.proposed(applying: applying, datedToday: datedToday) }
            return datedToday ? correctedDatedToday : corrected
        }

        /// What the Export window says under it.
        var note: String {
            if unnamed {
                return String(localized: "Not named yet — “CPL n” is the label a new CPL is given, not a name.")
            }
            if contradicts {
                let list = fields.map(\.label).joined(separator: ", ")
                return String(localized: "Says something this export does not: \(list).")
            }
            if dateIsNotToday {
                return String(localized: "Dated another day — written as it is unless updated.")
            }
            return ""
        }
    }

    /// What Update Names writes, from the rows listed: every name the export
    /// refuses, and a name that only carries a notice or another day's date
    /// when that was ticked — never a name nothing is wrong with, so
    /// correcting CPL 1 does not touch CPL 2. Each as typed over its correction, else the
    /// correction (dated today where ticked). CPL titles by composition; the
    /// names the helper makes (a ticked track's, the "XX" CPL's) as names
    /// typed over them, keyed as `cplNameOverrides` is.
    ///
    /// A notice is written only when its correction was ticked (`applying`).
    static func namesToWrite(_ issues: [NameIssue], edits: [NameTarget: String] = [:],
                             datedToday: Set<NameTarget> = [],
                             applying: [NameTarget: Set<ExportNameCheck.Field>] = [:])
        -> (titles: [UUID: String], overrides: [UUID: String]) {
        var titles: [UUID: String] = [:]
        var overrides: [UUID: String] = [:]
        for issue in issues
        where issue.blocks || datedToday.contains(issue.id) || !(applying[issue.id] ?? []).isEmpty {
            let name = (edits[issue.id]
                        ?? issue.proposed(datedToday: datedToday.contains(issue.id),
                                          applying: applying[issue.id] ?? []))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name != issue.current else { continue }
            switch issue.target {
            case .composition(let id): titles[id] = name
            case .track(let id): overrides[id] = name
            case .subtitleFree: overrides[subtitleFreeKey] = name
            }
        }
        return (titles, overrides)
    }

    /// The facts of an export for one composition's CPL — see
    /// `ExportNameFacts`. Version and territory only when the CPL stores its
    /// own (a later CPL with none reads the first one's), and the version
    /// only when it is not the untouched default: a stored 1 is what every
    /// CPL has until somebody says otherwise, so against it the name wins and
    /// the CPL is written with the name's version (`Stated(name:)`).
    static func facts(for composition: DCPComposition, in project: DCPProject, tracks: [Track],
                      packageType: String?, standard: DCPStandard?,
                      channels: Int?) -> ExportNameFacts {
        let ownEntry = composition.uuid == project.compositions.first?.uuid
            || project.compositionMetadata?[composition.uuid] != nil
        let own = project.cplMetadata(for: composition.uuid)
        return ExportNameFacts(
            subtitleLanguage: ExportNaming.subtitleFact(for: composition, tracks: tracks),
            packageType: packageType,
            standard: standard,
            frameRate: composition.editRateDen == 1 ? composition.editRateNum : nil,
            audioChannels: channels,
            aspectLetter: ExportNameCheck.aspectLetter(of: composition),
            versionNumber: ownEntry && own.versionNumber != DCPCPLMetadata().versionNumber
                ? own.versionNumber : nil,
            territory: ownEntry ? own.releaseTerritory : nil)
    }

    /// The facts for a CPL the helper names — a ticked track's, the "XX"
    /// one: its language, and the package's. The name decides its kind and
    /// version (they are written from it); a stored territory is compared.
    private func helperNamedFacts(subtitleLanguage: String) -> ExportNameFacts {
        let first = composition
        return ExportNameFacts(
            subtitleLanguage: subtitleLanguage,
            packageType: packageType,
            standard: standard,
            frameRate: first.flatMap { $0.editRateDen == 1 ? $0.editRateNum : nil },
            audioChannels: first.flatMap(essenceChannels),
            aspectLetter: first.flatMap(ExportNameCheck.aspectLetter(of:)),
            territory: project.cplMetadata.releaseTerritory)
    }

    private func issue(_ target: NameTarget, name: String,
                       facts: ExportNameFacts) -> NameIssue? {
        guard let check = ExportNameCheck.check(name, against: facts) else { return nil }
        return NameIssue(target: target, check: check)
    }

    /// Every name this export would write that is not named yet, contradicts
    /// it, or carries another day's date — in the order they are written.
    var nameIssues: [NameIssue] {
        var issues: [NameIssue] = []
        if compositionDriven {
            for comp in exportedCompositions {
                if DCPPackageName.isUnnamedCPLTitle(comp.title) {
                    issues.append(NameIssue(
                        target: .composition(comp.uuid), current: comp.title,
                        corrected: ExportNaming.proposedName(for: comp, project: project,
                                                             naming: naming, tracks: tracks,
                                                             copiedFrom: copiedTitles[comp.uuid]),
                        unnamed: true))
                } else if let found = issue(.composition(comp.uuid), name: comp.title,
                                            facts: Self.facts(for: comp, in: project, tracks: tracks,
                                                              packageType: packageType,
                                                              standard: standard,
                                                              channels: essenceChannels(comp))) {
                    issues.append(found)
                }
            }
        } else {
            for index in selectedTracks where tracks.indices.contains(index) {
                let track = tracks[index]
                if let found = issue(.track(track.id), name: resolvedCPLName(for: track),
                                     facts: helperNamedFacts(subtitleLanguage: Self.dcncLanguage(for: track))) {
                    issues.append(found)
                }
            }
        }
        if let free = subtitleFreeName,
           let found = issue(.subtitleFree, name: free,
                             facts: helperNamedFacts(subtitleLanguage: "XX")) {
            issues.append(found)
        }
        return issues
    }

    // MARK: Identity

    /// ContentKind: the name's content type, when ST 429-7 has a word for it;
    /// else the project's own kind.
    var contentKind: String {
        DCPExportPlanner.contentKind(forDCNCType: naming.contentType)
            ?? project.cplMetadata.contentKind
    }

    /// One composition's ContentKind: what its own name's content type says,
    /// when ST 429-7 has a word for it, else its own stored kind.
    func contentKind(of composition: DCPComposition) -> String {
        let stated = ISDCFNameParser.parse(composition.title).contentType
        return stated.flatMap(DCPExportPlanner.contentKind(forDCNCType:))
            ?? project.cplMetadata(for: composition.uuid).contentKind
    }

    /// What a name states, for the metadata of the CPL written under it.
    struct Stated {
        var title, aspect, territory, studio, facility: String?
        var versionNumber: Int?
        /// Read from the CPL's own name, not from the shared helper.
        var isOwnName = false

        /// The naming helper's fields.
        @MainActor init(helper naming: ISDCFNameModel) {
            title = naming.title.isEmpty ? nil : naming.title
            aspect = naming.aspectRatio.isEmpty ? nil : naming.aspectRatio
            territory = naming.territory
            studio = naming.studio.isEmpty ? nil : naming.studio
            facility = naming.facility.isEmpty ? nil : naming.facility
            versionNumber = naming.versionNumber
        }

        /// One CPL's own name, read back. A version the name states is
        /// the CPL's where the stored one is the untouched default
        /// (`metadata(for:)`): `FTR-2` over a stored 1 is written with
        /// VersionNumber 2. A name that states none leaves the stored one.
        init(name: String) {
            let parsed = ISDCFNameParser.parse(name)
            title = parsed.title
            aspect = parsed.aspect
            territory = parsed.territory
            studio = parsed.studio
            facility = parsed.facility
            versionNumber = parsed.contentType == nil ? nil : parsed.versionNumber
            isOwnName = true
        }
    }

    /// The ST 429-16 metadata for one CPL: its own stored metadata (what the
    /// Metadata tab shows), what its name states filling only what that
    /// leaves empty. The active area follows `cplName`.
    func metadata(for composition: DCPComposition?, cplName: String,
                  sound: DCPSoundInputs = DCPSoundInputs()) -> DCPPackageWriter.CompositionMetadata {
        metadata(for: composition, cplName: cplName, sound: sound,
                 stated: Stated(helper: naming))
    }

    func metadata(for composition: DCPComposition?, cplName: String,
                  sound: DCPSoundInputs = DCPSoundInputs(),
                  stated: Stated) -> DCPPackageWriter.CompositionMetadata {
        let own = project.cplMetadata(for: composition?.uuid)
        // A name that states no aspect (a free-text title) leaves the raster
        // to the CPL's own picture. Only a CPL with no picture at all takes
        // the helper's aspect — without one it would lose its whole ST 429-16
        // metadata asset; one with a picture took the first CPL's, a scope
        // active area on a flat picture.
        let hasPicture = composition?.reels.contains { $0.picture != nil } ?? false
        var metadata = DCPExportPlanner.compositionMetadata(
            from: project, composition: composition, packageName: cplName,
            fallbackAspectField: stated.aspect
                ?? (hasPicture || naming.aspectRatio.isEmpty ? nil : naming.aspectRatio),
            // The sound track file's own layout unless a routing states it
            // (RDD 52 §10.3.1), and its rate when nobody stated one — the
            // statement the Metadata tab shows (`DCPSoundStatement`).
            sound: sound)
        if own.contentTitleText == nil {
            metadata.fullContentTitle = stated.title ?? composition?.title ?? "Untitled"
        }
        if metadata.releaseTerritory == nil {
            metadata.releaseTerritory = DCPReleaseTerritory.cplCode(fromName: stated.territory)
        }
        // The same number the name's `FTR-<n>` states: the CPL's own name
        // for its own CPL, the helper's only where the CPL has no metadata
        // of its own.
        //
        // The name's version is written only over the untouched default of
        // 1. A version somebody set in the Metadata tab is written as set:
        // the name saying otherwise is a notice in the name list, and
        // neither side is changed unasked.
        if let version = stated.versionNumber,
           stated.isOwnName ? own.versionNumber == DCPCPLMetadata().versionNumber
                            : !project.hasOwnMetadataSlot(composition?.uuid) {
            metadata.versionNumber = version
        }
        if metadata.chain == nil { metadata.chain = "theatre" }
        if metadata.distributor == nil { metadata.distributor = stated.studio }
        if metadata.facility == nil { metadata.facility = stated.facility }
        return metadata
    }

    // MARK: Requests

    /// What the export queues, before the window adds how it is written.
    struct Built {
        var requests: [DCPPackageWriter.Request]
        /// Non-blocking, shown after the export.
        var warnings: [String] = []
        /// Reels whose subtitle cannot reach the package — asked about first.
        var undeliverable: [String] = []
        /// The project tracks the composition-driven reels are written from.
        var writtenTrackIDs: [UUID] = []
        /// CPLs in the first package.
        var versionCount: Int { requests.first?.versions.count ?? 1 }
    }

    /// The packages this export writes, with their names and identities.
    ///
    /// - Parameters:
    ///   - mediaMode: copy / rewrap / reference, as the window resolved it.
    ///   - sound: what a composition's sound is measured as (`DCPSoundInputs`).
    ///   - reelSubtitles: one composition's reels, as the window builds them
    ///     (warnings, undeliverable reels, tracks written).
    func build(mediaMode: DCPPackageWriter.MediaMode,
               sound: (DCPComposition?) -> DCPSoundInputs = { _ in DCPSoundInputs() },
               reelSubtitles: (DCPComposition, inout [String], inout [String], inout [UUID])
                   -> [DCPPackageWriter.ReelSubtitles] = { _, _, _, _ in [] }) -> Built {
        let composition = self.composition
        let compositionDriven = self.compositionDriven
        let selected = selectedTracks.filter(tracks.indices.contains)
        var built = Built(requests: [])

        let frameRate: FrameRate = compositionDriven || selected.isEmpty
            ? FrameRate.closest(to: composition?.editRate ?? 24)
            : tracks[selected[0]].effectiveFrameRate(default: .fps24)

        // One CPL per selected subtitle track, named for its language.
        func makeVersion(for track: Track) -> DCPPackageWriter.SubtitleVersion {
            let reels: [DCPPackageWriter.ReelSubtitles]
            if let composition {
                reels = ReelMapper.splitIntoReels(
                    track: track,
                    reelDurations: composition.reels.map(\.durationEditUnits),
                    editRate: composition.editRate)
            } else {
                reels = [DCPPackageWriter.ReelSubtitles(track: track)]
            }
            return DCPPackageWriter.SubtitleVersion(cplName: resolvedCPLName(for: track), reels: reels)
        }
        let trackVersions = compositionDriven ? [] : selected.map { makeVersion(for: tracks[$0]) }
        // OV only: an extra picture+sound-only "XX" CPL with no subtitles.
        let subtitleFreeVersion = subtitleFreeName.map {
            DCPPackageWriter.SubtitleVersion(cplName: $0, reels: [], isSubtitleFree: true)
        }

        // The name's content type and the CPL's ContentKind are one fact in
        // two spellings, so the name decides when ST 429-7 has a word for it.
        let kind = contentKind
        var metadata: DCPPackageWriter.CompositionMetadata?
        if standard == .smpte {
            metadata = self.metadata(for: composition, cplName: isdcfName,
                                     sound: sound(composition))
        }
        // A VF is only valid against the exact OV it references.
        if packageType == "VF", composition != nil {
            built.warnings.append(String(localized: "This VF references the assets of the OV it was built from. If the OV is corrected or re-authored, regenerate this VF from the NEW OV — a VF referencing assets its OV no longer ships will not ingest."))
        }

        var specs: [(name: String, versions: [DCPPackageWriter.SubtitleVersion])] = []
        if compositionDriven {
            // One CPL per composition, all in one package.
            var versions: [DCPPackageWriter.SubtitleVersion] = []
            for comp in exportedCompositions {
                let reelSubs = reelSubtitles(comp, &built.warnings, &built.undeliverable,
                                             &built.writtenTrackIDs)
                var version = DCPPackageWriter.SubtitleVersion(cplName: cplName(for: comp),
                                                               reels: reelSubs)
                // Each CPL states its own kind, version label, ratings and
                // ST 429-16 metadata, from its own name and its own stored
                // metadata — nothing from another CPL or from the helper.
                let own = project.cplMetadata(for: comp.uuid)
                version.ratings = DCPExportPlanner.ratings(from: own)
                version.contentKind = contentKind(of: comp)
                // Empty means this CPL's own name.
                version.contentVersionLabel = own.contentVersionLabel ?? version.cplName
                if standard == .smpte {
                    version.metadata = self.metadata(for: comp, cplName: version.cplName,
                                                     sound: sound(comp),
                                                     stated: Stated(name: version.cplName))
                }
                versions.append(version)
            }
            if let free = subtitleFreeVersion { versions.append(free) }
            specs.append((packageFolderName(cplNames: versions.map(\.cplName)), versions))
            // The same project track feeding two CPLs is almost always a
            // mix-up — both would carry identical subtitles.
            var used: [UUID: Int] = [:]
            var warnedPairs = Set<String>()
            for (i, comp) in exportedCompositions.enumerated() {
                for reel in comp.reels {
                    guard let id = reel.subtitle?.sourceTrackID else { continue }
                    if let first = used[id], first != i {
                        let key = "\(min(first, i))-\(max(first, i))"
                        if warnedPairs.insert(key).inserted {
                            built.warnings.append(String(localized: "The same subtitle track is used in CPL \(first + 1) and CPL \(i + 1) — both CPLs will carry identical subtitles."))
                        }
                    } else {
                        used[id] = i
                    }
                }
            }
        } else if perTrackVF {
            for (n, version) in trackVersions.enumerated() {
                specs.append((isdcfName(packageVersion: n + 1), [version]))
            }
        } else {
            var versions = trackVersions
            if let free = subtitleFreeVersion { versions.append(free) }
            specs.append((packageFolderName(cplNames: versions.map(\.cplName)), versions))
        }

        built.requests = specs.map { spec in
            // The package's own values are its first CPL's when that CPL
            // states them; they are what the writer falls back on.
            let first = spec.versions.first
            var request = DCPPackageWriter.Request(
                packageName: spec.name,
                contentKind: first?.contentKind ?? kind,
                // Without it the writer's default, "AlphaSub", went into the
                // CPL, PKL and ASSETMAP: an imported composition keeps the
                // issuer it arrived with, any other says the signer's
                // organisation — as `DCPExportPlanner` already did.
                // The first exported CPL's: a subset without CPL 1 took
                // CPL 1's.
                issuer: DCPIssuerName.resolve(issuerComposition?.issuer ?? ""),
                standard: standard,
                sourceComposition: composition,
                mediaMode: packageType == "OV" ? mediaMode : .reference,
                versions: spec.versions,
                frameRate: frameRate,
                metadata: first?.metadata ?? metadata)
            request.contentVersionLabel = first?.contentVersionLabel
                ?? project.cplMetadata.contentVersionLabel
            request.ratings = first?.ratings ?? DCPExportPlanner.ratings(from: project.cplMetadata)
            return request
        }
        return built
    }
}
