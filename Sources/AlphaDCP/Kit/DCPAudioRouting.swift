import Foundation
import AlphaSubDCPRead
import AlphaSubDCPNaming

// MARK: - 16-channel audio routing model (RDD 52 §10.3.1)
//
// Headless model behind `AudioImportSheet`: which source file (and which
// channel within that file) feeds each channel of a Main Sound Track File.
//
// The rules below are RDD 52's, and they bind a Bv2.1 package. A plain SMPTE
// or InterOp project is laid out per ST 429-2 Annex A instead — see
// `DCPChannelMap` and `slots(for:)`, which every layout question goes through.
// Assignments are stored against Table 3 channel numbers whatever the profile,
// so switching a project's profile renumbers the file without losing work.
//
// Normative basis — SMPTE RDD 52 (Bv2.1), with SMPTE ST 429-2 Annex A and
// ST 428-12 for the labels:
//
//   - §7.3: the audio sample rate SHALL be 48 kHz.
//   - §10.3.1: `ChannelAssignment` SHALL be the ST 429-2 Annex A.1
//     **Configuration 4** UL — an "open" configuration with no inherent
//     soundfield constraints. Because Configuration 4 pins nothing, the 16
//     channels SHALL instead be mapped per RDD 52 **Table 3**, which is a
//     FIXED container map, not a free 16-slot pool:
//       ch 1-6   main soundfield group (L/R/C/LFE/Ls/Rs or per-group variants)
//       ch 7     Hearing Impaired (HI)            — optional
//       ch 8     Visually Impaired-Narrative (VIN) — optional
//       ch 9, 10 reserved — SHALL be silent
//       ch 11/12 Lrs/Rrs (7.1 DS), Lc/Rc (7.1 SDDS), Cs (6.1); silent otherwise
//       ch 13    Motion Data (DBOX)               — optional
//       ch 14    FSK Sync Signal                  — optional (immersive only
//                in Table 3, exposed here because easyDCP offers it)
//       ch 15    Sign Language Video Stream       — optional (video essence,
//                not PCM audio — assigning audio is flagged)
//       ch 16    reserved — SHALL be silent
//   - §10.3.1: any channel marked "–" in Table 3 — 9, 10, 16, and every
//     channel unused by the chosen soundfield group — SHALL be recorded with
//     silence (all samples zero).
//   - §10.3.1: the channel layout SHALL remain constant across the entire
//     Composition. That is a per-project invariant, not a per-routing one —
//     this type cannot enforce it; the host/export path must (see the note on
//     `validate()`).
//   - §10.3.2: optional channels are identified through the ST 377-4 MCA
//     labelling framework; without it they are not machine-identifiable.
//
// `validate()` returns human-readable violations of everything that CAN be
// checked at routing time. What it cannot check is documented on the method.

// MARK: - What the package profile allows
//
// RDD 52 Table 3 is a Bv2.1 rule, and for a long time it was the ONLY rule this
// model knew: the sheet offered the 16-slot container, the five Table 3 optional
// channels and mandatory MCA labelling whatever the project's profile said. A
// SMPTE 429 or InterOp project was shown a layout its own package cannot carry.
//
// Two layouts, not three. Bv2.1 uses the fixed Table 3 map with its holes; plain
// SMPTE and InterOp both number the sound track file straight through per
// ST 429-2 Annex A — the soundfield group fills channels 1…n and the optional
// channels follow immediately after it. That is what the Annex A channel counts
// say (Configuration 1 is "5.1 with optional HI/VI" at 6 **or 8** channels, with
// nothing in between), and it is why a 7.1 DS package is eight channels — ten
// with HI and VI-N — rather than the twelve Table 3 needs.

/// How a profile numbers the channels of its Main Sound Track File.
public enum DCPChannelMap: Sendable, Equatable {
    /// RDD 52 §10.3.1 Table 3 — a fixed 16-slot container with silent holes.
    case table3
    /// ST 429-2 Annex A — the soundfield group, then the optional channels,
    /// with no gaps.
    case sequential
}

public extension DCPProfile {

    var audioChannelMap: DCPChannelMap { enforcesBv21 ? .table3 : .sequential }

    /// Whether a sound track file of this profile can carry ST 377-4 MCA
    /// labels at all. InterOp track files use the MXF-Interop label set; an
    /// MCA-labelled one would be a file no InterOp reader can account for.
    var allowsMCALabelling: Bool { standard == .smpte }

    /// RDD 52 §10.3.2 makes labelling mandatory rather than a preference —
    /// Configuration 4 *means* "described by MCA labels".
    var requiresMCALabelling: Bool { enforcesBv21 }

    /// The optional channels this profile can actually identify.
    ///
    /// Motion Data, FSK Sync and the Sign Language Video Stream are Table 3
    /// slots: outside the 16-slot container there is no channel number that
    /// means them and (without MCA) nothing to label them with, so offering
    /// them on a sequential layout would produce a file whose seventh channel
    /// is D-BOX motion data as far as only we know.
    var optionalAudioChannels: [(channel: Int, label: String, name: String)] {
        switch audioChannelMap {
        case .table3:
            return DCPAudioRouting.optionalChannelTable
        case .sequential:
            return DCPAudioRouting.optionalChannelTable.filter {
                $0.label == "HI" || $0.label == "VIN"
            }
        }
    }
}

/// The Bv2.1 main soundfield group. Raw values are the ST 428-12 MCA tag
/// symbols (`51`, `71`, `SDS`, `61`, `M`); `20` is the conventional stereo
/// prefix (ST 428-12 registers no stereo soundfield group, and asdcplib has
/// no `DCAudioSoundfield_20` enum).
public enum DCPSoundfieldGroup: String, Codable, CaseIterable, Sendable {
    case mono = "M"
    case stereo = "20"
    case fiveOne = "51"
    case sixOne = "61"
    case sevenOneDS = "71"
    case sevenOneSDDS = "SDS"

    public var displayName: String {
        switch self {
        case .mono: return "1.0 Mono"
        case .stereo: return "2.0 Stereo"
        case .fiveOne: return "5.1"
        case .sixOne: return "6.1"
        case .sevenOneDS: return "7.1 DS"
        case .sevenOneSDDS: return "7.1 SDDS"
        }
    }

    /// Main-group channels per RDD 52 Table 3. Channel numbers are 1-based;
    /// labels are the ST 429-2 / MCA tag symbols.
    public var channels: [(number: Int, label: String)] {
        switch self {
        case .mono:
            return [(3, "C")]
        case .stereo:
            return [(1, "L"), (2, "R")]
        case .fiveOne:
            return [(1, "L"), (2, "R"), (3, "C"), (4, "LFE"), (5, "Ls"), (6, "Rs")]
        case .sixOne:
            return [(1, "L"), (2, "R"), (3, "C"), (4, "LFE"), (5, "Ls"), (6, "Rs"),
                    (11, "Cs")]
        case .sevenOneDS:
            return [(1, "L"), (2, "R"), (3, "C"), (4, "LFE"), (5, "Lss"), (6, "Rss"),
                    (11, "Lrs"), (12, "Rrs")]
        case .sevenOneSDDS:
            return [(1, "L"), (2, "R"), (3, "C"), (4, "LFE"), (5, "Ls"), (6, "Rs"),
                    (11, "Lc"), (12, "Rc")]
        }
    }

    /// Prefix used in the CPL `MainSoundConfiguration` element, e.g. the "51"
    /// in "51/L,R,C,LFE,Ls,Rs". Matches `DCPPackageWriter.CompositionMetadata
    /// .soundConfig(channels:)` — mono is written "10", everything else uses
    /// the tag symbol.
    public var soundConfigPrefix: String {
        switch self {
        case .mono: return "10"
        default: return rawValue
        }
    }

    /// Channel number carrying a given tag symbol within this group, if any.
    public func channelNumber(forLabel label: String) -> Int? {
        channels.first { $0.label.caseInsensitiveCompare(label) == .orderedSame }?.number
    }
}

/// What a given 1-based DCP channel slot means under a routing.
public enum DCPChannelRole: Equatable, Sendable {
    /// Part of the main soundfield group; carries the group's tag symbol.
    case mainGroup(label: String)
    /// One of the RDD 52 optional channels (7, 8, 13, 14, 15).
    case optionalChannel(label: String, name: String)
    /// Channels 9, 10, 16 — shall be silent under every configuration.
    case mandatorySilence
    /// A "–" cell for the current group — shall be silent as an unused
    /// channel within the soundfield group.
    case unusedInGroup
}

/// One slot of the routing grid: the source feeding one DCP channel, or
/// explicit silence.
public struct DCPChannelAssignment: Codable, Sendable, Equatable {
    /// Absolute path of the source WAV. `nil` when the slot is silence or empty.
    public var sourcePath: String?
    /// 1-based channel index within the source file (mono files: 1).
    public var channelInFile: Int
    /// Explicit silence-fill — recorded as zero samples at export.
    public var isSilence: Bool

    // Probed source facts, filled by the UI from the WAV header. Read-only
    // display data; `validate()` cross-checks them against the norm.

    public var sourceChannelCount: Int?
    public var bitDepth: Int?
    public var sourceSampleRateHz: Int?
    public var sourceDurationSeconds: Double?

    public init(sourcePath: String? = nil,
                channelInFile: Int = 1,
                isSilence: Bool = false,
                sourceChannelCount: Int? = nil,
                bitDepth: Int? = nil,
                sourceSampleRateHz: Int? = nil,
                sourceDurationSeconds: Double? = nil) {
        self.sourcePath = sourcePath
        self.channelInFile = channelInFile
        self.isSilence = isSilence
        self.sourceChannelCount = sourceChannelCount
        self.bitDepth = bitDepth
        self.sourceSampleRateHz = sourceSampleRateHz
        self.sourceDurationSeconds = sourceDurationSeconds
    }

    /// The slot has content decided: either a source file or explicit silence.
    public var isAssigned: Bool { isSilence || sourcePath != nil }

    public static let silence = DCPChannelAssignment(isSilence: true)
}

/// The full 16-slot routing for one composition's Main Sound Track File.
public struct DCPAudioRouting: Codable, Sendable, Equatable {

    public static let totalChannels = 16

    /// RDD 52 §10.3.1 Table 3: silent under every configuration.
    public static let mandatorySilentChannels: Set<Int> = [9, 10, 16]

    /// RDD 52 §10.3.1 optional channels, in channel-number order:
    /// (channel, MCA tag symbol, human name).
    public static let optionalChannelTable: [(channel: Int, label: String, name: String)] = [
        (7, "HI", "Hearing Impaired"),
        (8, "VIN", "Visually Impaired-Narrative"),
        (13, "DBOX", "Motion Data"),
        (14, "FSKSync", "FSK Sync Signal"),
        (15, "SLVS", "Sign Language Video Stream"),
    ]

    public var soundfieldGroup: DCPSoundfieldGroup
    /// Enabled optional channels — subset of `optionalChannelTable` channels.
    public var optionalChannels: Set<Int>
    /// "Use Multi Channel Audio Labeling Framework" (ST 377-4, RDD 52 §10.3.2).
    public var useMCA: Bool
    /// Routing sample rate; shall be 48000 (RDD 52 §7.3).
    public var sampleRateHz: Int
    /// Keyed by 1-based DCP channel number. A missing key means "undecided" —
    /// recorded as silence at export, but distinct from explicit `isSilence`
    /// so the UI can show the operator what still needs attention.
    public var assignments: [Int: DCPChannelAssignment]

    // MARK: - ST 377-4 MCA labelling
    //
    // RDD 52 §10.3.2 requires the sound MXF to carry the MCA labelling
    // framework, and §10.3.1 requires ChannelAssignment = Configuration 4
    // (Wild Track Format). Config 4 means "the layout is described by MCA
    // labels", so claiming it WITHOUT labels — which is what we shipped —
    // produces a package easyDCP rejects with "MCA Framework Labeling is
    // required". The two go together or not at all.
    //
    // The string form below is asdcplib's `ASDCP_MCAConfigParser` syntax:
    // a soundfield group symbol, its channels in parentheses, then any
    // optional channels appended as bare symbols. Every form this produces
    // was verified against the vendored parser rather than inferred:
    //
    //     M(C)                           → 1 channel,  2 objects
    //     51(L,R,C,LFE,Ls,Rs)            → 6 channels, 7 objects
    //     61(L,R,C,LFE,Ls,Rs,Cs)         → 7 channels, 8 objects
    //     71(L,R,C,LFE,Lss,Rss,Lrs,Rrs)  → 8 channels, 9 objects
    //     SDS(L,R,C,LFE,Ls,Rs,Lc,Rc)     → 8 channels, 9 objects
    //     …,HI  …,VIN  …,DBOX  …,FSKSync  …,SLVS   all accepted
    //
    // The parser builds the AudioChannelLabelSubDescriptors, the
    // SoundfieldGroupLabelSubDescriptor and the MCALinkID that ties them
    // together — hence one more object than channels.

    /// The MCA configuration string for this routing, or nil when the layout
    /// cannot be labelled — either because the profile has no MCA framework
    /// (InterOp) or because the bundled asdcplib has no symbol for the group.
    ///
    /// **Stereo returns a bare channel list.** `20` is not a soundfield group
    /// symbol this asdcplib knows (`20(L,R)` fails to parse, verified), so a
    /// 2.0 routing is labelled per channel with no group. That is a real gap
    /// in the library, not a choice: the channels are still labelled, but a
    /// validator looking for a soundfield group will not find one.
    public func mcaConfigString(for profile: DCPProfile) -> String? {
        guard useMCA, profile.allowsMCALabelling else { return nil }

        let bed = soundfieldGroup.channels.map(\.label).joined(separator: ",")
        var parts: [String] = []
        switch soundfieldGroup {
        case .stereo:
            parts.append(bed)                       // no group symbol available
        default:
            parts.append("\(soundfieldGroup.rawValue)(\(bed))")
        }

        // Optional channels in channel-number order, so the string is stable
        // for a given routing and two exports of one project produce the same
        // labelling rather than a set-iteration shuffle.
        for entry in profile.optionalAudioChannels where optionalChannels.contains(entry.channel) {
            parts.append(entry.label)
        }
        return parts.joined(separator: ",")
    }

    /// Route one multichannel file across the soundfield group, starting at
    /// `channel`, channel for channel.
    ///
    /// A 5.1 file holds all six channels in order, so making the operator pick
    /// the same file six times and set "channel of source" by hand is busywork
    /// with six chances to get it wrong — and it is what easyDCP does for you.
    ///
    /// Stops at the end of the group or the end of the file. The slot the
    /// operator clicked is always written — an assignment that silently did
    /// nothing would be the one outcome they can neither see nor explain — but
    /// the slots it fans into never displace an earlier deliberate choice,
    /// whether that is another file or an explicit silence. Stems arrive one
    /// at a time, and importing the surrounds must not undo the L/R that came
    /// from a different file a minute ago.
    public mutating func spread(file path: String, channels: Int,
                                startingAt channel: Int,
                                apply: (inout DCPChannelAssignment, Int) -> Void = { _, _ in }) {
        let slots = soundfieldGroup.channels.map(\.number)
        guard let start = slots.firstIndex(of: channel) else { return }
        var sourceChannel = 1
        for slot in slots[start...] {
            guard sourceChannel <= channels else { break }
            let existing = assignments[slot]
            let spokenFor = existing?.isSilence == true
                || (existing?.isAssigned == true && existing?.sourcePath != path)
            // Advance the source channel even when skipping, or a six-channel
            // mix would feed its C into LFE and shift the whole bed down.
            if slot != channel && spokenFor { sourceChannel += 1; continue }
            var a = existing ?? DCPChannelAssignment()
            a.sourcePath = path
            a.isSilence = false
            a.channelInFile = sourceChannel
            a.sourceChannelCount = channels
            apply(&a, sourceChannel)
            assignments[slot] = a
            sourceChannel += 1
        }
    }

    /// What the writer should be asked for, given a project profile.
    ///
    /// A Bv2.1 package **must** carry MCA labelling (RDD 52 §10.3.2), so it
    /// cannot depend on the operator having opened the audio routing sheet —
    /// which is exactly how the first three attempts shipped unlabelled: the
    /// routing is optional and nobody had set one, so the export asked for
    /// nothing and got nothing.
    ///
    /// `"auto"` tells the writer to derive the standard Table 3 bed from the
    /// channel count of the essence it is writing. Nothing in the read path
    /// reports that count; the MXF descriptor does.
    ///
    /// **A plain ST 429-2 package is not labelled unless the operator asks.**
    /// It briefly was — 1.0.0b11 sent every SMPTE package an "auto-optional"
    /// sentinel, because ClairMeta warns on any channel assignment that is not
    /// Configuration 4. That reading was wrong, and easyDCP failed the result
    /// with "Audio Channel Format (Wild Track Format) not supported with MCA
    /// Framework": Configuration 4 alongside MCA sub-descriptors is defined by
    /// RDD 52:2020 §10.3.1, whose own footnote 4 ends "This usage is not
    /// specified in the current version of ST 429-2." ClairMeta's check cites
    /// RDD 52 and applies it to every DCP; the standard binds only Bv2.1.
    ///
    /// So: Bv2.1 labels always (§10.3.2 requires it). A plain ST 429-2 package
    /// labels only when the routing says so, and then declares Configuration 6
    /// — the ST 429-2 Annex A.2.2 MCA assignment — never Configuration 4. See
    /// `channelAssignmentConfig(for:)`.
    ///
    /// InterOp gets nothing at all. ST 377-4 is a SMPTE-only framework and an
    /// InterOp track file uses the MXF-Interop label set; labelling one would
    /// produce a file no InterOp reader can account for. That test comes
    /// FIRST: an InterOp project whose routing happens to carry `useMCA` — the
    /// default, and invisible until you open the sheet — used to label its
    /// sound MXF anyway, because the explicit string was consulted before the
    /// standard was.
    public static func exportConfig(routing: DCPAudioRouting?,
                                    profile: DCPProfile) -> String? {
        guard profile.allowsMCALabelling else { return nil }
        if profile.requiresMCALabelling {
            return routing?.mcaConfigString(for: profile) ?? "auto"
        }
        // Plain ST 429-2: the routing is the only thing that can ask for it.
        // A project with no routing at all — which is most of them — writes
        // exactly what it wrote before b11.
        guard let routing, routing.useMCA else { return nil }
        return routing.mcaConfigString(for: profile)
    }

    /// True when the routing can be fully labelled — i.e. the profile has the
    /// MCA framework and the soundfield group has a symbol the library
    /// recognises. Stereo is the one group that cannot, and the export says so
    /// rather than shipping a half-labelled MXF quietly.
    public func mcaLabellingIsComplete(for profile: DCPProfile) -> Bool {
        useMCA && profile.allowsMCALabelling && soundfieldGroup != .stereo
    }

    /// The ST 429-2 channel assignment this layout should declare when the
    /// file is not MCA-labelled (a plain SMPTE 429 package).
    ///
    /// This is the one fact a channel count cannot supply: 7.1 DS and 7.1
    /// SDDS are both eight channels, and only the soundfield group the
    /// operator chose says which. Mono and stereo have no configuration of
    /// their own and return nil.
    public var channelAssignmentConfig: DCPChannelAssignmentConfig? {
        switch soundfieldGroup {
        case .fiveOne:      return .fiveOne
        case .sixOne:       return .sixOne
        case .sevenOneDS:   return .sevenOneDS
        case .sevenOneSDDS: return .sevenOneSDDS
        case .mono, .stereo: return nil
        }
    }

    /// What the sound track file shall declare in `ChannelAssignment`, given
    /// the profile — the single fact the b11 package got wrong.
    ///
    ///   Bv2.1, labelled           Configuration 4 (RDD 52 §10.3.1). The
    ///                             writer's own default, so nil is enough.
    ///   ST 429-2, labelled        Configuration 6 — the ST 429-2 Annex A.2.2
    ///                             MCA assignment. Configuration 4 here is
    ///                             what easyDCP rejects, and RDD 52 footnote 4
    ///                             says the pairing is not in ST 429-2.
    ///   not labelled              the Annex A configuration of the layout,
    ///                             falling through to the channel count when
    ///                             the layout has none.
    ///
    /// `nil` means "writer, decide" — never "declare nothing"; an unlabelled
    /// sound track file is rejected outright.
    public static func channelAssignmentConfig(routing: DCPAudioRouting?,
                                               profile: DCPProfile,
                                               labelled: Bool,
                                               assignment: DCPSoundChannelAssignment = .automatic)
        -> DCPChannelAssignmentConfig? {
        // Bv2.1 is not a choice: RDD 52 §10.3.1 says Configuration 4, full
        // stop. The setting only governs plain ST 429-2 and InterOp, where the
        // standard names no single answer and the industry has picked one.
        if profile.requiresMCALabelling { return labelled ? .wildTrack : routing?.channelAssignmentConfig }
        if assignment == .wildTrack { return .wildTrack }
        // InterOp: no ST 429-2 label at all unless the operator asked for Wild
        // Track ("Default is no label (valid for Interop only)" — asdcp-wrap).
        // The layout's own configuration made ClairMeta warn on every InterOp
        // package; nil lets the writer leave ChannelAssignment out.
        if profile.standard == .interop { return nil }
        guard labelled else { return routing?.channelAssignmentConfig }
        return .mca
    }

    public init(soundfieldGroup: DCPSoundfieldGroup = .fiveOne,
                optionalChannels: Set<Int> = [],
                useMCA: Bool = true,
                sampleRateHz: Int = 48000,
                assignments: [Int: DCPChannelAssignment] = [:]) {
        self.soundfieldGroup = soundfieldGroup
        self.optionalChannels = optionalChannels
        self.useMCA = useMCA
        self.sampleRateHz = sampleRateHz
        self.assignments = assignments
    }

    // MARK: Roles and labels

    /// What a stored slot means under `profile`.
    ///
    /// The argument is always the Table 3 channel number, because that is how
    /// a routing is *stored* whichever profile reads it — 7.1 DS keeps its
    /// rear surrounds on 11 and 12 in the model even when the file it
    /// describes writes them as channels 7 and 8. Switching a project's
    /// profile then keeps every assignment the operator made instead of
    /// scattering them across a renumbered grid. `slots(for:)` is what maps
    /// the stored key to the channel the file will actually carry.
    public func role(of channel: Int, profile: DCPProfile) -> DCPChannelRole {
        if let main = soundfieldGroup.channels.first(where: { $0.number == channel }) {
            return .mainGroup(label: main.label)
        }
        if let opt = profile.optionalAudioChannels.first(where: { $0.channel == channel }) {
            return .optionalChannel(label: opt.label, name: opt.name)
        }
        switch profile.audioChannelMap {
        case .table3:
            // Table 3's own reserved rows, and the "–" cells of the group.
            return Self.mandatorySilentChannels.contains(channel)
                ? .mandatorySilence : .unusedInGroup
        case .sequential:
            // No holes to be silent in: a key outside the group and outside
            // the profile's optional channels is simply not part of the file.
            return .unusedInGroup
        }
    }

    /// One channel of the sound track file this routing describes.
    public struct Slot: Sendable, Equatable {
        /// 1-based channel number **in the written file**.
        public let channel: Int
        /// Key into `assignments` — the Table 3 channel number.
        public let key: Int
        public let role: DCPChannelRole

        public init(channel: Int, key: Int, role: DCPChannelRole) {
            self.channel = channel
            self.key = key
            self.role = role
        }
    }

    /// The channels of the sound track file, in file order.
    ///
    /// Bv2.1 is the full sixteen, holes included — they are real channels that
    /// must be written silent. A sequential profile lists only what the file
    /// has: the soundfield group, then the enabled optional channels.
    public func slots(for profile: DCPProfile) -> [Slot] {
        switch profile.audioChannelMap {
        case .table3:
            return (1...Self.totalChannels).map {
                Slot(channel: $0, key: $0, role: role(of: $0, profile: profile))
            }
        case .sequential:
            var slots = soundfieldGroup.channels.enumerated().map {
                Slot(channel: $0.offset + 1, key: $0.element.number,
                     role: .mainGroup(label: $0.element.label))
            }
            for opt in profile.optionalAudioChannels
            where optionalChannels.contains(opt.channel) {
                slots.append(Slot(channel: slots.count + 1, key: opt.channel,
                                  role: .optionalChannel(label: opt.label, name: opt.name)))
            }
            return slots
        }
    }

    /// How the operator should be told about a stored slot: the channel the
    /// file will carry it on when it has one, the stored key when it does not
    /// (a leftover from another profile, which is exactly what needs saying).
    func channelReference(forKey key: Int, profile: DCPProfile) -> String {
        guard let slot = slots(for: profile).first(where: { $0.key == key }) else {
            return "\(key)"
        }
        return "\(slot.channel)"
    }

    /// Full display name of a channel slot ("Left", "Left Side Surround",
    /// "Hearing Impaired", "-" for silent/unused slots).
    public func channelDisplayName(_ channel: Int, profile: DCPProfile) -> String {
        switch role(of: channel, profile: profile) {
        case .mainGroup(let label): return Self.displayName(forLabel: label)
        case .optionalChannel(_, let name): return name
        case .mandatorySilence, .unusedInGroup: return "-"
        }
    }

    public static func displayName(forLabel label: String) -> String {
        switch label {
        case "L": return "Left"
        case "R": return "Right"
        case "C": return "Center"
        case "LFE": return "LFE"
        case "Ls": return "Left Surround"
        case "Rs": return "Right Surround"
        case "Lss": return "Left Side Surround"
        case "Rss": return "Right Side Surround"
        case "Lrs": return "Left Rear Surround"
        case "Rrs": return "Right Rear Surround"
        case "Lc": return "Left Center"
        case "Rc": return "Right Center"
        case "Cs": return "Center Surround"
        default: return label
        }
    }

    // MARK: CPL sound configuration

    /// The CPL `MainSoundConfiguration` string, generated from the routing —
    /// never hand-typed: "<group>/<labels in channel order>", with enabled
    /// optional channels appended after the main group. E.g. "51/L,R,C,LFE,Ls,Rs"
    /// or "51/L,R,C,LFE,Ls,Rs,HI,VIN".
    ///
    /// The element lists the mix, so the string is the same under either
    /// channel map; only Bv2.1 pads it out to the sixteen Table 3 slots, and
    /// that padding belongs to the writer, which knows the container it wrote.
    /// (InterOp has no CompositionMetadataAsset at all, so nothing consumes
    /// this there.)
    public func mainSoundConfiguration(for profile: DCPProfile) -> String {
        var labels = soundfieldGroup.channels.map(\.label)
        for opt in profile.optionalAudioChannels where optionalChannels.contains(opt.channel) {
            labels.append(opt.label)
        }
        return soundfieldGroup.soundConfigPrefix + "/" + labels.joined(separator: ",")
    }

    // MARK: File-name auto-detection

    /// What a source file's name tells us about its intended slot.
    public enum SourceFileHint: Equatable, Sendable {
        /// Mono WAV whose name declares its channel ("…_L.wav", "…_LFE.WAV").
        case monoChannel(label: String)
        /// Interleaved 5.1 WAV (name carries a ".5.1." marker) — feeds the
        /// group's six channels in file order.
        case interleaved51
        case unknown
    }

    /// Detects channel intent from file-name suffixes (`_L`, `_R`, `_C`,
    /// `_LFE`, `_Ls`, `_Rs`, and the 7.1/6.1 variants) and interleaved markers
    /// (".5.1."), so dropping six mono WAVs can fill the grid.
    public static func hint(forFileName name: String) -> SourceFileHint {
        let base = (name as NSString).deletingPathExtension
        let lowered = base.lowercased()
        if lowered.contains(".5.1.") || lowered.hasSuffix(".5.1")
            || lowered.contains("_5.1_") || lowered.hasSuffix("_5.1") {
            return .interleaved51
        }
        let tokens = base.split { $0 == "_" || $0 == "." || $0 == "-" || $0 == " " }
        guard let last = tokens.last else { return .unknown }
        let token = String(last)
        let known: Set<String> = ["L", "R", "C", "LFE", "Ls", "Rs", "Lss", "Rss",
                                  "Lrs", "Rrs", "Lc", "Rc", "Cs", "HI", "VIN", "M"]
        for label in known where token.caseInsensitiveCompare(label) == .orderedSame {
            return .monoChannel(label: label)
        }
        // Rear surrounds spelled "surround rear" — what several mix stages
        // export ("…_Lsr.wav"). Without these a 7.1 DS set lost its rears.
        let aliases = ["Lsr": "Lrs", "Rsr": "Rrs"]
        for (alias, label) in aliases where token.caseInsensitiveCompare(alias) == .orderedSame {
            return .monoChannel(label: label)
        }
        return .unknown
    }

    /// The DCP channel a declared label maps to under the current group and
    /// enabled optional channels. "M" (mono content) maps to the mono group's
    /// Center slot; HI/VIN map to 7/8 when those optionals are enabled.
    public func suggestedChannel(forLabel label: String, profile: DCPProfile) -> Int? {
        if label.caseInsensitiveCompare("M") == .orderedSame {
            return soundfieldGroup == .mono ? 3 : nil
        }
        if let ch = soundfieldGroup.channelNumber(forLabel: label) { return ch }
        if let opt = profile.optionalAudioChannels.first(where: {
            $0.label.caseInsensitiveCompare(label) == .orderedSame
        }), optionalChannels.contains(opt.channel) {
            return opt.channel
        }
        return nil
    }

    /// Fills undecided slots from file names. Returns the files that could
    /// not be placed (unknown hint, or their slot was already taken).
    ///
    /// `channelCount` reports how many channels a file actually holds, when
    /// the caller can find out. It is what makes this work on a sound MXF
    /// pulled out of an existing DCP: those are named `AUDIO_<uuid>.mxf`, the
    /// filename hints find nothing in that, and every one of them used to come
    /// back as "could not place". A file with more than one channel is fanned
    /// across the soundfield group and the name is not consulted at all — the
    /// container knows better than the label someone typed.
    public mutating func autoAssign(files: [URL],
                                    profile: DCPProfile,
                                    channelCount: ((URL) -> Int?)? = nil) -> [URL] {
        var leftovers: [URL] = []
        for file in files {
            if let count = channelCount?(file), count > 1 {
                // All-or-nothing, as the `.interleaved51` case already is:
                // there is no click here to read an intent from, so a bed that
                // would land on top of an existing assignment is reported
                // rather than guessed at.
                let slots = soundfieldGroup.channels
                guard let first = slots.first?.number,
                      slots.allSatisfy({ assignments[$0.number]?.isAssigned != true })
                else {
                    leftovers.append(file)
                    continue
                }
                spread(file: file.path, channels: count, startingAt: first)
                continue
            }
            switch Self.hint(forFileName: file.lastPathComponent) {
            case .monoChannel(let label):
                guard let ch = suggestedChannel(forLabel: label, profile: profile),
                      assignments[ch]?.isAssigned != true else {
                    leftovers.append(file)
                    continue
                }
                assignments[ch] = DCPChannelAssignment(sourcePath: file.path, channelInFile: 1)
            case .interleaved51:
                let main = soundfieldGroup.channels
                guard soundfieldGroup == .fiveOne,
                      main.allSatisfy({ assignments[$0.number]?.isAssigned != true }) else {
                    leftovers.append(file)
                    continue
                }
                for (index, slot) in main.enumerated() {
                    assignments[slot.number] = DCPChannelAssignment(sourcePath: file.path,
                                                                    channelInFile: index + 1)
                }
            case .unknown:
                leftovers.append(file)
            }
        }
        return leftovers
    }

    // MARK: Silence fill

    /// One-click satisfaction of RDD 52 §10.3.1's silence rules: channels
    /// 9, 10 and 16 are set to explicit silence (replacing any mistaken
    /// source), and every "–" slot of the current group is set to silence
    /// too — an assigned source there is a Table 3 violation, so the fill
    /// replaces it. Main-group and enabled-optional slots are left alone —
    /// silence there is a creative decision, not a compliance one.
    ///
    /// Bv2.1 only: the sequential profiles have no reserved slots to fill,
    /// because they have no slots the mix does not use.
    public mutating func silenceFillReservedChannels() {
        for ch in Self.mandatorySilentChannels {
            assignments[ch] = .silence
        }
        for ch in 1...Self.totalChannels {
            if case .unusedInGroup = role(of: ch, profile: .smpteBv21) {
                assignments[ch] = .silence
            }
        }
    }

    /// Unique source files referenced by the routing, in channel order.
    public func sourceFiles() -> [URL] {
        var seen = Set<String>()
        var urls: [URL] = []
        for ch in 1...Self.totalChannels {
            guard let path = assignments[ch]?.sourcePath, seen.insert(path).inserted else { continue }
            urls.append(URL(fileURLWithPath: path))
        }
        return urls
    }

    // MARK: Export reading

    /// True when any slot routes real audio (a source file rather than
    /// explicit silence or an undecided slot). A routing with no sources
    /// describes an all-silent container, which a generated silent sound MXF
    /// honours exactly; a routing WITH sources describes audio this build
    /// cannot write yet, and the export path must say so rather than ship a
    /// package that silently disagrees with its own CPL.
    public var hasAssignedSources: Bool {
        assignments.values.contains { $0.sourcePath != nil && !$0.isSilence }
    }

    /// The size of the PCM container this routing describes.
    ///
    /// Under Table 3 that is the highest channel number carrying content, gaps
    /// included, because the gaps are channels too (5.1 → 6, 5.1+HI/VIN → 8,
    /// 7.1 DS → 12, 6.1 → 11, stereo → 2). Under a sequential layout it is
    /// simply how many channels the file has (7.1 DS → 8, +HI/VIN → 10), which
    /// is what the ST 429-2 Annex A counts say.
    public func containerChannelCount(for profile: DCPProfile) -> Int {
        switch profile.audioChannelMap {
        case .table3:
            return max(soundfieldGroup.channels.map(\.number).max() ?? 0,
                       optionalChannels.filter { ch in
                           profile.optionalAudioChannels.contains { $0.channel == ch }
                       }.max() ?? 0)
        case .sequential:
            return slots(for: profile).count
        }
    }

    /// The routing as the sound track file will carry it: one assignment per
    /// container channel, in the order the file writes them.
    ///
    /// This is `slots(for:)` resolved through `effectiveAssignment` — so the
    /// essence, the CPL's MainSoundConfiguration and the MCA labels all come
    /// from one description of the layout. Deriving the channel order a second
    /// time for the writer is exactly how a package ends up with its centre
    /// channel in the LFE slot and nothing to show for it but a complaint from
    /// the cinema.
    public func containerChannels(for profile: DCPProfile) -> [DCPChannelAssignment] {
        slots(for: profile).map { effectiveAssignment(forChannel: $0.key, profile: profile) }
    }

    /// What an export path must write for a channel, given the routing.
    ///
    /// RDD 52 §10.3.1's silence rules WIN over any stored assignment:
    /// channels 9, 10 and 16 and every slot the current group does not use
    /// are silence even if a source was (mistakenly) stored there —
    /// `validate()` flags that mistake, but a persisted routing can carry it,
    /// so the guarantee is enforced here rather than trusted. An optional
    /// channel that is not enabled is outside the container and also reads
    /// as silence, as does an undecided slot (missing key).
    public func effectiveAssignment(forChannel channel: Int,
                                    profile: DCPProfile) -> DCPChannelAssignment {
        switch role(of: channel, profile: profile) {
        case .mandatorySilence, .unusedInGroup:
            return .silence
        case .optionalChannel where !optionalChannels.contains(channel):
            return .silence
        case .mainGroup, .optionalChannel:
            guard let stored = assignments[channel], stored.isAssigned else { return .silence }
            return stored
        }
    }

    // MARK: Validation

    /// Human-readable violations of the RDD 52 constraints that are checkable
    /// from the routing alone. An empty result means the routing is safe to
    /// hand to the export path.
    ///
    /// NOT enforceable here, by design:
    ///   - "The layout shall remain constant across the whole Composition"
    ///     (§10.3.1) — that is a cross-reel, per-project invariant; one
    ///     routing value cannot see the other reels. The host must reuse one
    ///     `DCPAudioRouting` for the whole composition (or diff routings at
    ///     export).
    ///   - Actual silence of recorded samples — the model can only promise
    ///     zero-fill for silent slots; the MXF writer must honour `isSilence`.
    ///   - MCA sub-descriptor correctness in the MXF (`useMCA` == true only
    ///     records the intent; writing ST 377-4 labels is the writer's job,
    ///     and our vendored asdcplib cannot emit them yet).
    public func validate(for profile: DCPProfile) -> [String] {
        var violations: [String] = []
        let isTable3 = profile.audioChannelMap == .table3

        // RDD 52 §7.3 for Bv2.1; the other profiles are bound by what this
        // app writes, which is a 48 kHz MainSoundSampleRate in every CPL.
        //
        // Every number below goes into its sentence as text. An Int in a
        // localized string is formatted for the locale — "48 000 Hz" in
        // French, "48,000 Hz" in English — and a sample rate or a channel
        // number is an identifier, not a quantity to be grouped.
        if sampleRateHz != 48000 {
            let rate = "\(sampleRateHz)"
            if isTable3 {
                violations.append(String(localized: "Sample rate is \(rate) Hz; RDD 52 §7.3 requires 48000 Hz."))
            } else {
                violations.append(String(localized: "Sample rate is \(rate) Hz; a DCP sound track file is written at 48000 Hz."))
            }
        }

        // Slot sanity.
        for (ch, assignment) in assignments.sorted(by: { $0.key < $1.key }) {
            let slot = "\(ch)"
            guard (1...Self.totalChannels).contains(ch) else {
                violations.append(String(localized: "Channel \(slot) is outside the 16-channel container (RDD 52 §10.3.1)."))
                continue
            }
            guard assignment.isAssigned, !assignment.isSilence else { continue }
            let reference = channelReference(forKey: ch, profile: profile)
            let group = soundfieldGroup.displayName
            let profileName = profile.displayName

            switch role(of: ch, profile: profile) {
            case .mandatorySilence:
                violations.append(String(localized: "Channel \(reference) shall be silent (RDD 52 §10.3.1 Table 3) — remove the source or use Silence Fill."))
            case .unusedInGroup where isTable3:
                violations.append(String(localized: "Channel \(reference) is not used by the \(group) soundfield group and shall be silent (RDD 52 §10.3.1)."))
            case .unusedInGroup:
                // No hole to be silent in — the slot is simply not written.
                // Usually a leftover from editing the routing under Bv2.1.
                violations.append(String(localized: "A \(profileName) package lays its channels out in order, so a \(group) mix has no slot \(slot) — that source will not be written."))
            case .optionalChannel(_, let name) where !optionalChannels.contains(ch):
                violations.append(String(localized: "Channel \(reference) (\(name)) is assigned but not enabled in Optional Channels."))
            case .mainGroup, .optionalChannel:
                break
            }

            if ch == 15 {
                violations.append(String(localized: "Channel 15 is the Sign Language Video Stream slot — a video essence, not PCM audio (RDD 52 §10.3.1)."))
            }
            if let path = assignment.sourcePath,
               !FileManager.default.fileExists(atPath: path) {
                violations.append(String(localized: "Source file for channel \(reference) does not exist: \(path)"))
            }
            if let rate = assignment.sourceSampleRateHz, rate != 48000 {
                let sourceRate = "\(rate)"
                violations.append(String(localized: "Channel \(reference) source is \(sourceRate) Hz; sources must be 48000 Hz — resample before import."))
            }
            if let count = assignment.sourceChannelCount,
               !(1...count).contains(assignment.channelInFile) {
                let inFile = "\(assignment.channelInFile)"
                let sourceWidth = "\(count)"
                violations.append(String(localized: "Channel \(reference) reads channel \(inFile) of a \(sourceWidth)-channel source."))
            }
        }

        // One source channel can feed only one DCP channel.
        var feeder: [String: Int] = [:]
        for (ch, assignment) in assignments.sorted(by: { $0.key < $1.key }) {
            guard let path = assignment.sourcePath, !assignment.isSilence else { continue }
            let key = "\(path)#\(assignment.channelInFile)"
            if let first = feeder[key] {
                let name = URL(fileURLWithPath: path).lastPathComponent
                let earlier = channelReference(forKey: first, profile: profile)
                let later = channelReference(forKey: ch, profile: profile)
                let inFile = "\(assignment.channelInFile)"
                violations.append(String(localized: "Channels \(earlier) and \(later) both read channel \(inFile) of \"\(name)\"; each source channel can feed only one DCP channel."))
            } else {
                feeder[key] = ch
            }
        }

        // §10.3.2 — under Table 3 an optional channel is identified by its MCA
        // label and nothing else, because its slot number is fixed whether the
        // channel is there or not. A sequential layout identifies it by
        // position (ST 429-2 Annex A: HI and VI-N follow the soundfield
        // group), so labelling is a good idea there rather than a requirement.
        let enabledOptional = profile.optionalAudioChannels
            .filter { optionalChannels.contains($0.channel) }
        if isTable3 && !useMCA && !enabledOptional.isEmpty {
            let names = enabledOptional.map(\.name).joined(separator: ", ")
            violations.append(String(localized: "Optional channels (\(names)) require the Multi Channel Audio Labeling framework (RDD 52 §10.3.2) — enable it or deselect them."))
        }

        // A SMPTE sound track file must declare SOMETHING: "Not Labeled" is
        // not a value a DCP may carry, and easyDCP rejects it outright. Mono
        // and stereo have no ST 429-2 Annex A configuration of their own, so
        // MCA labelling is the only thing that can describe them.
        if !isTable3, profile.allowsMCALabelling, !useMCA,
           channelAssignmentConfig == nil {
            let layout = soundfieldGroup.displayName
            violations.append(String(localized: "A \(layout) layout has no ST 429-2 channel assignment of its own, so without MCA labelling the sound track file declares none — enable the labelling framework or choose a 5.1/6.1/7.1 layout."))
        }

        // ISDCF Doc 4: the channel count of a sound track file is even. The
        // Table 3 container always is (sixteen); a sequential one can land on
        // seven (6.1) or nine (7.1 + HI) and be rejected at QC for it.
        let width = containerChannelCount(for: profile)
        if !isTable3, width > 0, width % 2 != 0 {
            let channels = "\(width)"
            violations.append(String(localized: "A \(channels)-channel sound track file has an odd channel count; ISDCF Doc 4 expects an even one — add or remove an optional channel."))
        }

        return violations
    }
}
