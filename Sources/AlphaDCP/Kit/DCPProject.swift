import Foundation
import AlphaSubCore
import AlphaSubJ2K
import AlphaSubDCPNaming
import AlphaSubDCPRead

// MARK: - The AlphaDCP document
//
// Everything a DCP mastering session needs, as one Codable value.
//
// This replaces three incompatible storage mechanisms inherited from the
// combined app:
//
//   1. `[DCPComposition]` JSON-encoded into `SubtitleDocument.featureMetadata`
//      under "dcp_reel_contexts" — an opaque `[String: Data]` sidecar meant for
//      *inert* beta payload, not for a feature's primary state.
//   2. Reel bindings smuggled through `Track.metadata` as the string keys
//      `dcp_reel_local` / `dcp_reel_index` / `dcp_reel_cpl`, and subtitle
//      appearance through ten more `dcp_font_*` keys.
//   3. SwiftUI `@State` in the authoring panel for the ISDCF naming fields,
//      package type, media mode and CPL name overrides — which did not survive
//      a relaunch at all.
//
// Making it one value also makes undo cheap (snapshot a struct rather than the
// whole subtitle document) and makes "cancel" in the reel editor actually
// restore everything, including tracks created during the sheet.

public struct DCPProject: Codable, Sendable, Equatable {

    /// The format this project was written in. Bumped with every
    /// `DCPProjectUpgrader` step, so an older AlphaDCP refuses the file instead
    /// of opening it and dropping what it cannot read. Checked on open,
    /// mirroring `DocumentFeatureRegistry.canOpen(version:)` for `.alphasub`.
    ///
    ///   1 — everything up to AlphaDCP 1.2.0 (the number never moved then)
    ///   2 — 1.2.1: sound routed from WAV files became a sound source
    public var formatVersion: Int

    public var id: UUID

    /// The document's own name. Deliberately *not* the CPL `ContentTitleText` —
    /// that lives in `cplMetadata`, because one project can emit several CPLs.
    public var title: String

    /// InterOp or SMPTE. One per package: every CPL in a package shares it, so
    /// this is authoritative and `DCPComposition.standard` is advisory.
    ///
    /// Kept in step with `profile` automatically — set the profile, not this.
    public var standard: DCPStandard

    /// InterOp / SMPTE 429 / SMPTE Bv2.1 — the question asked at project start.
    ///
    /// Stored as an Optional on purpose. Synthesised `Codable` decodes an
    /// Optional with `decodeIfPresent`, so a project written before this field
    /// existed still opens; a non-optional with a default would throw
    /// `keyNotFound`, which is the exact trap `isAuthoredFlag` fell into.
    /// Read and write through `profile`, never this.
    public var profileRaw: DCPProfile?

    /// Subtitle sources currently open in AlphaSUB: source id → the handoff
    /// archive AlphaSUB is editing.
    ///
    /// Persisted, because it used to live only in memory — so quitting
    /// AlphaDCP, or having it replaced by an update, silently severed the
    /// link. Nothing announced it: AlphaSUB went on saving into an archive
    /// nobody was reading, and the corrections stopped arriving with no error
    /// anywhere. "It works once and then it doesn't" is what that looks like
    /// from the outside.
    ///
    /// Optional for the same reason `profileRaw` is: synthesised `Codable`
    /// decodes an Optional with `decodeIfPresent`, so a project written before
    /// this field existed still opens. Keyed by UUID *string* so the JSON is a
    /// plain object rather than Swift's alternating-array encoding of
    /// `[UUID: String]`.
    public var handoffLinks: [String: String]?

    /// The package profile, deriving a sensible answer for older projects.
    ///
    /// Setting it also sets `standard`, because roughly 180 places branch on
    /// `standard` and a project whose two fields disagreed would write the
    /// wrong schema silently.
    public var profile: DCPProfile {
        get { profileRaw ?? DCPProfile.detected(standard: standard, declaresBv21: false) }
        set {
            profileRaw = newValue
            standard = newValue.standard
        }
    }

    /// What the sound track file declares in `ChannelAssignment`, resolving an
    /// unmade choice against the profile.
    ///
    /// A SMPTE package that has never been told otherwise declares Wild Track
    /// (Configuration 4). It used to declare the layout's own Annex A
    /// configuration — Configuration 1 for 5.1 — which is what ST 429-2 says
    /// and what every validator except ClairMeta is happy with. ClairMeta's
    /// `check_sound_cpl_channel_assignments` cites RDD 52 §10.3.1 and applies
    /// it to every DCP:
    ///
    ///     if cf in configurations and cf != 4:  # its table has keys 1–5
    ///         self.error(...)
    ///
    /// so a correct 5.1 package was flagged on every QC run — a warning an
    /// operator cannot answer without knowing that the byte lives in the MXF
    /// and not in the CPL's `MainSoundConfiguration`. Wild Track is also what
    /// DaVinci Resolve and easyDCP write, so it is the value labs actually
    /// receive.
    ///
    /// Crucially this is Configuration 4 with NO MCA sub-descriptors. It is
    /// the pairing of the two that 1.0.0b11 shipped and easyDCP rejected
    /// ("Audio Channel Format (Wild Track Format) not supported with MCA
    /// Framework"); unlabelled Configuration 4 is a plain ST 429-2 value.
    ///
    /// `.automatic` remains selectable and still means the layout's own
    /// configuration, for a lab that asks for it. InterOp is left alone: ST
    /// 377-4 and the RDD 52 reading behind this both post-date it.
    /// Whether a Version File can be made at all. A VF references an Original
    /// Version's picture and sound by asset id; that needs existing track
    /// files — a DCP that was imported or whose MXFs were added. A project
    /// whose picture and sound all come from linked videos and WAVs has no OV
    /// to reference until it is exported, so it can only be an OV.
    public var canBeVersionFile: Bool {
        compositions.contains { composition in
            composition.reels.contains { reel in
                (reel.picture != nil && reel.pictureSourceID == nil)
                    || (reel.sound != nil && reel.soundSourceID == nil)
            }
        }
    }

    public var effectiveSoundChannelAssignment: DCPSoundChannelAssignment {
        if let chosen = packaging.soundChannelAssignmentChoice { return chosen }
        // Whether this package will carry MCA labels is the routing's answer,
        // and it is the same call the planner makes — asking it here keeps the
        // default from contradicting the file it is defaulting for.
        let labelled = DCPAudioRouting.exportConfig(routing: audioRouting,
                                                    profile: profile) != nil
        return DCPSoundChannelAssignment.standardDefault(for: profile, labelled: labelled)
    }

    /// The CPL tabs. `DCPComposition` is reused unchanged from `AlphaSubDCPRead`
    /// so imported packages and authored ones share one reel/asset graph.
    public var compositions: [DCPComposition]

    /// The pool the reel editor draws from, replacing `SubtitleDocument.tracks`.
    public var subtitleSources: [DCPSubtitleSource]

    /// ISDCF DCNC name fields. Previously `@State`, so it was lost on relaunch.
    public var naming: ISDCFNamingState

    /// Package type, media mode, signing and encryption. Previously `@State`.
    public var packaging: DCPPackagingOptions

    /// SMPTE ST 429-16 composition metadata. Previously assembled ad hoc at
    /// export time and then discarded.
    ///
    /// The metadata of the FIRST composition — and of the only one, in most
    /// projects. A later composition's is in `compositionMetadata`; ask
    /// `cplMetadata(for:)` rather than reading either directly.
    public var cplMetadata: DCPCPLMetadata

    /// Metadata of the compositions after the first, keyed by composition
    /// UUID.
    ///
    /// ContentKind, ContentVersion, the RatingList and the ST 429-16 metadata
    /// asset each belong to ONE composition playlist (ST 429-7 §6, ST 429-16
    /// §5.4), not to the package. With one value for the project, a package of
    /// two CPLs was imported keeping only the first one's — and updating it in
    /// place wrote that first CPL's version label, territory, ratings and
    /// subtitle languages over the second's.
    ///
    /// Optional so a project written before this existed still decodes; a
    /// composition with no entry reads the first composition's metadata, which
    /// is what every such project already exported.
    public var compositionMetadata: [UUID: DCPCPLMetadata]?

    /// Composition marker tracks (ST 429-7). New — the combined app had none.
    public var markers: [DCPMarkerSet]

    /// Media brought into the project but not necessarily placed on a reel yet
    /// — the NLE-style bin. Kept in the document so a project reopens with its
    /// bin intact; the files themselves stay where they are on disk.
    public var assetPool: DCPAssetPool

    /// The 16-channel WAV routing behind the audio import sheet (RDD 52
    /// §10.3.1). One per project, because the channel layout must stay
    /// constant across the whole composition. Optional so a project written
    /// before this field existed still decodes; `nil` reads as "no routing"
    /// and the export planner falls back to the CPL metadata's hand-picked
    /// sound configuration.
    public var audioRouting: DCPAudioRouting?

    /// Sound linked into the project and written as a sound track file per
    /// reel at export — see `DCPSoundSource`. Optional so a project written
    /// before sources existed still decodes (a non-optional array with a
    /// default throws `keyNotFound` on old JSON).
    public var soundSources: [DCPSoundSource]?

    /// Video linked into the project as picture, encoded per reel at export —
    /// see `DCPPictureSource`. Optional for old JSON, as above.
    public var pictureSources: [DCPPictureSource]?

    /// Per-composition CPL name overrides, keyed by composition UUID.
    /// (The combined app keyed these by *track* id, which broke as soon as a
    /// composition had more than one subtitle.)
    public var cplNameOverrides: [UUID: String]

    /// Root of the imported source package, if this project started from one.
    public var sourcePackagePath: String?

    /// Security-scoped bookmarks for every external file the project
    /// references, keyed by the path as stored elsewhere in the document.
    /// Without these, a reopened project loses access to its own media.
    public var bookmarks: [String: Data]

    public init(id: UUID = UUID(),
                title: String = "",
                standard: DCPStandard = .smpte,
                profile: DCPProfile? = nil,
                compositions: [DCPComposition] = [],
                subtitleSources: [DCPSubtitleSource] = [],
                naming: ISDCFNamingState = .init(),
                packaging: DCPPackagingOptions = .init(),
                cplMetadata: DCPCPLMetadata = .init(),
                markers: [DCPMarkerSet] = [],
                assetPool: DCPAssetPool = .init(),
                audioRouting: DCPAudioRouting? = nil,
                soundSources: [DCPSoundSource]? = nil,
                pictureSources: [DCPPictureSource]? = nil,
                cplNameOverrides: [UUID: String] = [:],
                sourcePackagePath: String? = nil,
                bookmarks: [String: Data] = [:]) {
        self.formatVersion = Self.currentFormatVersion
        self.id = id
        self.title = title
        // The profile is authoritative when given; otherwise it is inferred
        // from the standard, so a caller that only knows "SMPTE" still gets a
        // coherent project.
        self.standard = profile?.standard ?? standard
        self.profileRaw = profile
        self.compositions = compositions
        self.subtitleSources = subtitleSources
        self.naming = naming
        self.packaging = packaging
        self.cplMetadata = cplMetadata
        self.markers = markers
        self.assetPool = assetPool
        self.audioRouting = audioRouting
        self.soundSources = soundSources
        self.pictureSources = pictureSources
        self.cplNameOverrides = cplNameOverrides
        self.sourcePackagePath = sourcePackagePath
        self.bookmarks = bookmarks
    }

    public static let currentFormatVersion = 2

    /// Every field added after v1 must be optional or defaulted, so an older
    /// document still decodes. This mirrors the lesson from `isAuthoredFlag` in
    /// `DCPAssetRef`: a non-optional `Bool` with a default still throws
    /// `keyNotFound` on legacy JSON.
    public var canOpen: Bool { formatVersion <= Self.currentFormatVersion }

    // MARK: Lookup

    public func composition(_ id: UUID) -> DCPComposition? {
        compositions.first { $0.uuid == id }
    }

    /// The metadata the CPL of `compositionID` is written with.
    ///
    /// The first composition (and nil, and an id this project does not hold)
    /// answers `cplMetadata`; a later one answers its own entry, falling back
    /// to the first's when it has none.
    public func cplMetadata(for compositionID: UUID?) -> DCPCPLMetadata {
        guard let compositionID, compositionID != compositions.first?.uuid,
              let own = compositionMetadata?[compositionID] else { return cplMetadata }
        return own
    }

    /// True when `compositionID` names a composition after the first — the
    /// ones whose metadata lives in `compositionMetadata`.
    public func hasOwnMetadataSlot(_ compositionID: UUID?) -> Bool {
        guard let compositionID, let first = compositions.first?.uuid else { return false }
        return compositionID != first && compositions.contains { $0.uuid == compositionID }
    }

    public func subtitleSource(_ id: UUID) -> DCPSubtitleSource? {
        subtitleSources.first { $0.id == id }
    }

    /// True when at least one composition carries subtitles there are cues to
    /// look at: a source on a reel, bound to a composition's reel, or parsed
    /// out of an imported package's CPL.
    ///
    /// A subtitle that only sits in the Assets does not count — it is in no
    /// composition, so there is nothing of the film's to inspect yet.
    public var hasSubtitlesInAComposition: Bool {
        let onAReel = Set(compositions.flatMap(\.reels).compactMap { $0.subtitle?.sourceTrackID })
        return subtitleSources.contains { source in
            onAReel.contains(source.id)
                || source.compositionID != nil
                || source.binding.compositionID != nil
        }
    }

    /// Sources bound to a specific reel of a specific composition.
    public func subtitleSources(forReel reelIndex: Int,
                                of compositionID: UUID) -> [DCPSubtitleSource] {
        subtitleSources.filter {
            $0.binding == .reelLocal(compositionID: compositionID, reelIndex: reelIndex)
        }
    }
}

// MARK: - ISDCF naming state

/// The DCNC name fields, as edited in the naming sheet. Held as entered rather
/// than as a composed string so the name can be rebuilt when any field changes
/// and stays consistent with `cplMetadata`.
public struct ISDCFNamingState: Codable, Sendable, Equatable {
    public var filmTitle: String
    public var contentType: String       // FTR, TLR, TSR, SHR, ADV, PSA…
    public var aspectRatio: String       // F, S, C
    public var language: String          // e.g. "EN-XX"
    public var territory: String         // e.g. "INT" / "FR"
    public var audioType: String         // 51, 71, 20, MOS…
    public var resolution: String        // 2K, 4K
    public var studio: String
    public var date: String              // YYYYMMDD
    public var facility: String
    public var packageType: String       // OV, VF
    /// When set, overrides the composed name entirely.
    public var manualOverride: String?

    public init(filmTitle: String = "", contentType: String = "FTR",
                aspectRatio: String = "F", language: String = "",
                territory: String = "INT", audioType: String = "51",
                resolution: String = "2K", studio: String = "",
                date: String = "", facility: String = "",
                packageType: String = "OV", manualOverride: String? = nil) {
        self.filmTitle = filmTitle
        self.contentType = contentType
        self.aspectRatio = aspectRatio
        self.language = language
        self.territory = territory
        self.audioType = audioType
        self.resolution = resolution
        self.studio = studio
        self.date = date
        self.facility = facility
        self.packageType = packageType
        self.manualOverride = manualOverride
    }
}

// MARK: - Packaging options

/// How the sound track file describes its channel layout in
/// `ChannelAssignment` — SMPTE ST 429-2 Annex A's "Channel Configuration".
///
/// Two schools, and the industry has moved between them:
///
///   .automatic   The layout's own Annex A configuration (5.1 → Config 1,
///                7.1 DS → Config 5, and so on), or Configuration 6 when the
///                file carries ST 377-4 MCA labels. What this app has always
///                written.
///   .wildTrack   Configuration 4, "Wild Track Format" — the channels are not
///                a named preset, they are whatever the MCA labels (or the
///                delivery spec) say. This is what DaVinci Resolve defaults to
///                and what easyDCP writes, and ClairMeta's
///                `check_sound_cpl_channel_assignments` errors on ANY other
///                assignment, citing ISDCF Doc 4 and RDD 52 §10.3.1.
///
/// Kept as a choice rather than a new default because of what happened in
/// 1.0.0b11: Configuration 4 PAIRED WITH MCA sub-descriptors made easyDCP
/// 4.3.4 fail all four CPLs of a 7.1 package — "Audio Channel Format (Wild
/// Track Format) not supported with MCA Framework" — and RDD 52 footnote 4
/// says that pairing is not specified in ST 429-2 at all. Whether Resolve
/// writes Config 4 with or without labels is the thing this setting exists to
/// let an operator determine, on their own packages, against their own
/// validator.
public enum DCPSoundChannelAssignment: Int, Codable, Sendable, CaseIterable {
    case automatic = 0
    case wildTrack = 1

    public var label: String {
        switch self {
        case .automatic: return "Automatic (channel layout)"
        case .wildTrack: return "Wild Track Format"
        }
    }

    /// As shown for a profile: under InterOp "automatic" writes no channel
    /// assignment at all, and the menu says so.
    public func label(interop: Bool) -> String {
        guard interop, self == .automatic else { return label }
        return String(localized: "None (InterOp)")
    }

    /// What a project that has never been told otherwise declares. SMPTE gets
    /// Wild Track (Configuration 4); InterOp gets no channel assignment at
    /// all (see `DCPAudioRouting.channelAssignmentConfig`). Reasoned about in
    /// `DCPProject.effectiveSoundChannelAssignment`, and shared with the
    /// export paths that build a Request without a `DCPProject` in hand — two
    /// builders that disagree ship a CPL describing audio the package does not
    /// contain.
    ///
    /// `labelled` is not optional, and the b11 regression is why. Configuration
    /// 4 alongside ST 377-4 MCA sub-descriptors is RDD 52's pairing, which its
    /// own footnote 4 says "is not specified in the current version of ST
    /// 429-2", and easyDCP rejects it on a plain package: "Audio Channel Format
    /// (Wild Track Format) not supported with MCA Framework." A labelled file
    /// therefore defers to the profile rule — Configuration 6 on plain ST
    /// 429-2 — rather than taking this default.
    public static func standardDefault(for profile: DCPProfile,
                                       labelled: Bool) -> DCPSoundChannelAssignment {
        guard !labelled else { return .automatic }
        return profile.standard == .smpte ? .wildTrack : .automatic
    }
}

public struct DCPPackagingOptions: Codable, Sendable, Equatable {
    public enum PackageType: String, Codable, Sendable { case ov, vf }

    public var packageType: PackageType
    /// Emit one VF per subtitle track instead of a single multi-subtitle VF.
    public var separateVFPerTrack: Bool
    /// Also emit a CPL with no subtitle track (labs sometimes ask for both).
    public var includeSubtitleFreeCPL: Bool
    /// Generate a silent PCM sound asset when the composition has none.
    public var addSilentAudio: Bool
    public var silentChannels: Int
    public var signPackage: Bool
    public var encrypt: Bool

    /// The JPEG 2000 data rate, in Mb/s, for pictures made from linked videos
    /// at export. Optional so projects saved before it existed still open (a
    /// defaulted non-optional throws `keyNotFound`); nil is "none chosen",
    /// and what that makes is `pictureMbps(for:)`.
    public var pictureBitRateMbps: Int?

    /// Whether "none chosen" is the default of the picture's container —
    /// 110 Mb/s in 2K, 245 Mb/s in 4K (Paul, 2026-12-30) — rather than DCI's
    /// ceiling. True in every project made since; absent from every project
    /// saved before, where none chosen was 250 Mb/s and stays 250: a package
    /// made again from an old project must not come out at less than half
    /// its rate because the app was updated. Optional for the same reason
    /// as the rate.
    public var pictureBitRateFollowsContainer: Bool?

    /// DCI's 250 Mb/s: the ceiling, and "none chosen" in a project saved
    /// before the default followed the container.
    public static let maximumPictureBitRateMbps = 250

    /// The rate a picture is made at when none was chosen. 245 and not 250
    /// in 4K: aimed at the ceiling, every dense reel passes the 245 Mb/s
    /// that the QC calls the safe average.
    public static func defaultPictureBitRateMbps(for container: DCIContainer) -> Int {
        switch container {
        case .k2: return 110
        case .k4: return 245
        }
    }

    /// The rate, in Mb/s, a picture in `container` is made at: the chosen
    /// one, which is every picture's, or the default; held between 1 Mb/s
    /// and DCI's ceiling.
    public func pictureMbps(for container: DCIContainer) -> Int {
        let mbps = pictureBitRateMbps
            ?? (pictureBitRateFollowsContainer == true
                ? Self.defaultPictureBitRateMbps(for: container)
                : Self.maximumPictureBitRateMbps)
        return min(max(1, mbps), Self.maximumPictureBitRateMbps)
    }

    /// What the encoder is asked for, in bits per second.
    public func pictureBitRate(for container: DCIContainer) -> Int {
        pictureMbps(for: container) * 1_000_000
    }

    /// What the sound track file declares in `ChannelAssignment`.
    ///
    /// Optional so that projects saved before this existed decode as absent —
    /// a non-optional with a default still throws `keyNotFound`. Absent now
    /// means "the operator never chose", which is a different thing from
    /// choosing `.automatic`, and the profile decides what it resolves to:
    /// see `DCPProject.effectiveSoundChannelAssignment`.
    public var soundChannelAssignmentRaw: Int?

    /// What the operator actually picked, or nil if they never opened the
    /// picker. Prefer `DCPProject.effectiveSoundChannelAssignment` for
    /// anything that writes an MXF — this one cannot see the profile.
    public var soundChannelAssignmentChoice: DCPSoundChannelAssignment? {
        get { soundChannelAssignmentRaw.flatMap(DCPSoundChannelAssignment.init(rawValue:)) }
        set { soundChannelAssignmentRaw = newValue?.rawValue }
    }

    public var soundChannelAssignment: DCPSoundChannelAssignment {
        get { soundChannelAssignmentChoice ?? .automatic }
        set { soundChannelAssignmentRaw = newValue.rawValue }
    }

    public init(packageType: PackageType = .ov,
                separateVFPerTrack: Bool = false,
                includeSubtitleFreeCPL: Bool = false,
                addSilentAudio: Bool = false,
                silentChannels: Int = 6,
                signPackage: Bool = false,
                encrypt: Bool = false,
                // nil, not `.automatic`: a fresh project has made no choice,
                // and the profile-aware default depends on that distinction.
                soundChannelAssignment: DCPSoundChannelAssignment? = nil,
                pictureBitRateMbps: Int? = nil,
                // What a project made now gets; one read from a file has
                // what the file says, and an old file says nothing.
                pictureBitRateFollowsContainer: Bool? = true) {
        self.packageType = packageType
        self.separateVFPerTrack = separateVFPerTrack
        self.includeSubtitleFreeCPL = includeSubtitleFreeCPL
        self.addSilentAudio = addSilentAudio
        self.silentChannels = silentChannels
        self.signPackage = signPackage
        self.encrypt = encrypt
        self.soundChannelAssignmentRaw = soundChannelAssignment?.rawValue
        self.pictureBitRateMbps = pictureBitRateMbps
        self.pictureBitRateFollowsContainer = pictureBitRateFollowsContainer
    }
}

// MARK: - CPL metadata (SMPTE ST 429-16)

/// Composition metadata. RDD 52 §8.6.1 requires `CompositionMetadataAsset` to be
/// present and **all fields populated where values are available** — and
/// explicitly requires that an unknown value be signalled by the *absence* of
/// the optional element, not by an empty one. Hence the optionals: `nil` means
/// "omit the element", which is materially different from "".
public struct DCPCPLMetadata: Codable, Sendable, Equatable {
    public var contentTitleText: String?
    public var annotationText: String?
    /// ST 429-7 ContentKind. `feature` triggers the RDD 52 §8.5 FFEC+FFMC rule.
    public var contentKind: String
    public var contentVersionLabel: String?
    public var releaseTerritory: String?
    /// ST 429-16 VersionNumber. RDD 52 §8.6.2: default to 1 when unspecified.
    public var versionNumber: Int
    public var chain: String?
    public var distributor: String?
    public var facility: String?
    public var luminanceFootLamberts: Double?
    public var mainSoundConfiguration: String?
    public var mainSoundSampleRateHz: Int?
    public var mainPictureStoredWidth: Int?
    public var mainPictureStoredHeight: Int?
    public var mainPictureActiveWidth: Int?
    public var mainPictureActiveHeight: Int?
    /// Whether the active area above was typed by someone (true) or follows
    /// the DCNC aspect field of the CPL's name (false).
    ///
    /// nil — every project saved before this existed — is decided by the
    /// numbers themselves: an active area that differs from the stored raster
    /// says something the raster does not, so it is kept; one that merely
    /// repeats the raster was never a statement and gives way to the name.
    /// See `DCPExportPlanner.pictureAreas`.
    public var mainPictureActiveAreaIsManual: Bool?
    public var mainSubtitleLanguages: [String]
    public var additionalSubtitleLanguages: [String]
    public var ratings: [ContentRating]

    public struct ContentRating: Codable, Sendable, Equatable {
        public var agency: String
        public var rating: String
        public init(agency: String, rating: String) {
            self.agency = agency
            self.rating = rating
        }
    }

    public init(contentTitleText: String? = nil,
                annotationText: String? = nil,
                contentKind: String = "feature",
                contentVersionLabel: String? = nil,
                releaseTerritory: String? = nil,
                versionNumber: Int = 1,
                chain: String? = nil,
                distributor: String? = nil,
                facility: String? = nil,
                luminanceFootLamberts: Double? = nil,
                mainSoundConfiguration: String? = nil,
                mainSoundSampleRateHz: Int? = nil,
                mainPictureStoredWidth: Int? = nil,
                mainPictureStoredHeight: Int? = nil,
                mainPictureActiveWidth: Int? = nil,
                mainPictureActiveHeight: Int? = nil,
                mainSubtitleLanguages: [String] = [],
                additionalSubtitleLanguages: [String] = [],
                ratings: [ContentRating] = []) {
        self.contentTitleText = contentTitleText
        self.annotationText = annotationText
        self.contentKind = contentKind
        self.contentVersionLabel = contentVersionLabel
        self.releaseTerritory = releaseTerritory
        self.versionNumber = versionNumber
        self.chain = chain
        self.distributor = distributor
        self.facility = facility
        self.luminanceFootLamberts = luminanceFootLamberts
        self.mainSoundConfiguration = mainSoundConfiguration
        self.mainSoundSampleRateHz = mainSoundSampleRateHz
        self.mainPictureStoredWidth = mainPictureStoredWidth
        self.mainPictureStoredHeight = mainPictureStoredHeight
        self.mainPictureActiveWidth = mainPictureActiveWidth
        self.mainPictureActiveHeight = mainPictureActiveHeight
        self.mainSubtitleLanguages = mainSubtitleLanguages
        self.additionalSubtitleLanguages = additionalSubtitleLanguages
        self.ratings = ratings
    }

    /// RDD 52 §8.1 recommends the CPL `AnnotationText` match `ContentTitleText`
    /// exactly, because TMS and ingest systems display it.
    public var annotationMatchesTitle: Bool {
        guard let a = annotationText, let t = contentTitleText else { return false }
        return a == t
    }
}
