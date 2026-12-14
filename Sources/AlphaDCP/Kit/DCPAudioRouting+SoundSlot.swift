import Foundation
import AlphaSubDCPRead
import AlphaSubDCPNaming

// MARK: - A WAV put where the sound goes
//
// An operator with one interleaved mix drags it onto a reel's sound slot. That
// is the gesture everyone tries first, and it was refused with a message
// pointing at Import Audio — after which the reel still said "none", because
// the routing Import Audio saves is project state that reaches the reels only
// at export. The package got the sound; nothing on screen said so.
//
// These answer the two questions the reel editor, the Bin and the timeline now
// ask: what routing does dropping this file make, and which reels will the
// routed sound actually be written into.

extension DCPAudioRouting {

    /// The soundfield group an interleaved file's channel count implies.
    ///
    /// Eight channels is 7.1 DS, the common one — but 7.1 SDDS and 5.1 with
    /// HI/VI-N are eight as well, which is why this is only ever a suggestion
    /// shown in the Import Audio sheet, never applied without it.
    public static func soundfieldGroup(forInterleavedChannelCount count: Int) -> DCPSoundfieldGroup? {
        switch count {
        case 1: return .mono
        case 2: return .stereo
        case 6: return .fiveOne
        case 7: return .sixOne
        case 8: return .sevenOneDS
        default: return nil
        }
    }

    /// Whether any channel of the routing reads audio from the file at `path`.
    public func takesAudio(fromPath path: String) -> Bool {
        assignments.values.contains { $0.sourcePath == path && !$0.isSilence }
    }

    /// The routing after taking audio from one more file.
    ///
    /// A mono file whose name declares its channel ("Mix_C.wav") is one stem of
    /// a set: it goes to that channel and every other assignment stays. Any
    /// other file is the mix itself and REPLACES the routing — its channels
    /// feed the soundfield group its channel count implies, in file order,
    /// which is ST 429-2's order (L, R, C, LFE, Ls, Rs…). A WAV states no
    /// channel order, so the caller shows the result for the operator to
    /// confirm rather than writing it straight into the package.
    public func adding(sourceAt path: String, channelCount: Int, profile: DCPProfile,
                       bitDepth: Int? = nil, sampleRateHz: Int? = nil,
                       durationSeconds: Double? = nil) -> DCPAudioRouting {
        func probed(_ assignment: inout DCPChannelAssignment) {
            assignment.sourceChannelCount = channelCount
            assignment.bitDepth = bitDepth
            assignment.sourceSampleRateHz = sampleRateHz
            assignment.sourceDurationSeconds = durationSeconds
        }
        var routing = self
        let name = URL(fileURLWithPath: path).lastPathComponent
        if channelCount == 1, case .monoChannel(let label) = Self.hint(forFileName: name) {
            guard let channel = routing.suggestedChannel(forLabel: label, profile: profile)
            else { return routing }
            var assignment = DCPChannelAssignment(sourcePath: path, channelInFile: 1)
            probed(&assignment)
            routing.assignments[channel] = assignment
            return routing
        }
        routing.assignments = [:]
        routing.optionalChannels = []
        if let group = Self.soundfieldGroup(forInterleavedChannelCount: channelCount),
           !(group == .sevenOneDS && soundfieldGroup == .sevenOneSDDS) {
            routing.soundfieldGroup = group
        }
        // A fresh routing, so labelling starts where the Import Audio sheet
        // starts one: required under Bv2.1, off where ST 429-2 leaves it
        // optional, impossible under InterOp.
        routing.useMCA = profile.requiresMCALabelling
        guard let first = routing.soundfieldGroup.channels.first?.number else { return routing }
        routing.spread(file: path, channels: channelCount, startingAt: first) { assignment, _ in
            probed(&assignment)
        }
        return routing
    }
}

// MARK: - Stem sets
//
// A mix stage delivers a 5.1 as six mono files named by channel —
// "…_A01_L.wav", "…_A01_R.wav", "…_A01_LFE.wav". Picking one of them (a row's
// Browse, a drop on a sound slot) filled one row, and the other five had to be
// found and browsed one at a time: the names said exactly where each went, and
// nothing read them.

extension DCPAudioRouting {

    /// Channel labels a stem's name can end in, in the order a routing lists them.
    static let stemLabelOrder = ["L", "R", "C", "LFE", "Ls", "Rs", "Lss", "Rss",
                                 "Lrs", "Rrs", "Lc", "Rc", "Cs", "HI", "VIN", "M"]

    /// The channel label a mono stem's file name ends in, if it ends in one.
    public static func stemLabel(forFileName name: String) -> String? {
        if case .monoChannel(let label) = hint(forFileName: name) { return label }
        return nil
    }

    /// The set a channel-named stem belongs to: the files in its folder whose
    /// names differ from it only in the channel suffix. Includes the file
    /// itself, in routing order; empty when the name carries no channel.
    public static func stemSet(containing url: URL) -> [URL] {
        guard let label = stemLabel(forFileName: url.lastPathComponent) else { return [] }
        let ext = url.pathExtension.lowercased()
        let base = url.deletingPathExtension().lastPathComponent
        // The suffix is the file's own token, whatever its case or alias.
        guard let token = base.split(whereSeparator: { "_.- ".contains($0) }).last else { return [url] }
        let prefix = String(base.dropLast(token.count))
        let folder = url.deletingLastPathComponent()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
        else { return [url] }
        var found: [(order: Int, url: URL)] = []
        var seen = Set<String>()
        for name in names where !name.hasPrefix(".") {      // AppleDouble "._…" on SMB shares
            let candidate = folder.appendingPathComponent(name)
            guard candidate.pathExtension.lowercased() == ext else { continue }
            let candidateBase = candidate.deletingPathExtension().lastPathComponent
            guard candidateBase.count > prefix.count, candidateBase.hasPrefix(prefix),
                  let candidateLabel = stemLabel(forFileName: name),
                  // Only a channel after the shared prefix — "…_A01_L" and
                  // "…_A01_R", never "…_A02_L".
                  !candidateBase.dropFirst(prefix.count).contains(where: { "_.- ".contains($0) }),
                  let order = stemLabelOrder.firstIndex(of: candidateLabel),
                  seen.insert(candidateLabel).inserted else { continue }
            _ = label
            found.append((order, candidate))
        }
        return found.sorted { $0.order < $1.order }.map(\.url)
    }

    /// The soundfield group a set of stem labels implies.
    public static func soundfieldGroup(forStemLabels labels: Set<String>) -> DCPSoundfieldGroup {
        if !labels.isDisjoint(with: ["Lc", "Rc"]) { return .sevenOneSDDS }
        if !labels.isDisjoint(with: ["Lss", "Rss", "Lrs", "Rrs"]) { return .sevenOneDS }
        if labels.contains("Cs") { return .sixOne }
        if !labels.isDisjoint(with: ["LFE", "Ls", "Rs"]) { return .fiveOne }
        if labels.contains("C") && !labels.isDisjoint(with: ["L", "R"]) { return .fiveOne }
        if labels.isDisjoint(with: ["L", "R"]) { return .mono }
        return .stereo
    }

    /// The routing a stem set makes: the group its labels imply, each stem on
    /// its channel, HI and VI-N switched on when the set has them. Replaces
    /// the routing, as a mix does. Stems the group has no slot for come back
    /// in `unplaced`, so the caller can say which were left out.
    public func adding(stems: [URL], profile: DCPProfile)
        -> (routing: DCPAudioRouting, unplaced: [URL]) {
        var routing = self
        routing.assignments = [:]
        routing.optionalChannels = []
        let labelled = stems.compactMap { url in
            Self.stemLabel(forFileName: url.lastPathComponent).map { (label: $0, url: url) }
        }
        routing.soundfieldGroup = Self.soundfieldGroup(forStemLabels: Set(labelled.map(\.label)))
        routing.useMCA = profile.requiresMCALabelling
        for stem in labelled {
            if let optional = profile.optionalAudioChannels.first(where: {
                $0.label.caseInsensitiveCompare(stem.label) == .orderedSame
            }) {
                routing.optionalChannels.insert(optional.channel)
            }
        }
        var unplaced: [URL] = []
        for stem in labelled {
            guard let channel = routing.suggestedChannel(forLabel: stem.label, profile: profile),
                  routing.assignments[channel] == nil else {
                unplaced.append(stem.url)
                continue
            }
            var assignment = DCPChannelAssignment(sourcePath: stem.url.path, channelInFile: 1)
            assignment.sourceChannelCount = 1
            if let probe = DCPWAVProbe.probe(stem.url) {
                assignment.sourceChannelCount = probe.channelCount
                assignment.bitDepth = probe.bitsPerSample
                assignment.sourceSampleRateHz = probe.sampleRateHz
                assignment.sourceDurationSeconds = probe.durationSeconds
            }
            routing.assignments[channel] = assignment
        }
        return (routing, unplaced)
    }
}

// MARK: - Stems as one asset
//
// Routed correctly, the six stems of a 5.1 still sat in the Bin as six sound
// assets of the same length — nothing said they were one mix, and the MXFs
// beside them ("FILM-7.1") each read as a whole soundtrack. The pool keeps one
// entry per file; these group them for display, by the name they share.

extension DCPAudioRouting {

    /// What a channel-named stem shares with the rest of its mix — its folder
    /// and name up to the channel suffix — with the label that suffix carries.
    static func stemParts(of path: String) -> (key: String, name: String, label: String)? {
        let url = URL(fileURLWithPath: path)
        guard let label = stemLabel(forFileName: url.lastPathComponent) else { return nil }
        let base = url.deletingPathExtension().lastPathComponent
        guard let token = base.split(whereSeparator: { "_.- ".contains($0) }).last else { return nil }
        let prefix = String(base.dropLast(token.count))
        let name = String(prefix.reversed().drop(while: { "_.- ".contains($0) }).reversed())
        let key = (url.deletingLastPathComponent().path + "/" + prefix + "." + url.pathExtension)
            .lowercased()
        return (key, name.isEmpty ? base : name, label)
    }

    /// The mix a set of files is, when they are all stems of one:
    /// "ExampleFilm_R709__2048x858_20260910_A01". Nil otherwise.
    public static func stemSetName(of files: [URL]) -> String? {
        let parts = files.map { stemParts(of: $0.path) }
        guard let first = parts.first ?? nil,
              parts.allSatisfy({ $0?.key == first.key }) else { return nil }
        return first.name
    }
}

/// One mix delivered as mono stems, as the Bin shows it.
public struct DCPStemGroup: Identifiable, Sendable, Equatable {
    public var id: String { key }
    /// Folder + shared name + extension, lowercased — what makes files one mix.
    public let key: String
    /// The shared name, without the channel suffix or its separator.
    public let name: String
    /// The layout the stems' names imply.
    public let layout: DCPSoundfieldGroup
    /// The stems, in routing order (L, R, C, LFE, Ls, Rs…).
    public let assets: [DCPPoolAsset]
}

extension DCPAssetPool {

    /// Mono WAV stems in the pool that share a name up to their channel
    /// suffix, grouped — two or more to a group, first-seen order. A stem
    /// whose channel appears twice in its group keeps the first file.
    public func stemGroups() -> [DCPStemGroup] {
        var order: [String] = []
        var names: [String: String] = [:]
        var members: [String: [(label: String, asset: DCPPoolAsset)]] = [:]
        for asset in assets where asset.kind == .sound && !asset.canPlaceOnReel
            && (asset.channelCount ?? 1) == 1 {
            guard let parts = DCPAudioRouting.stemParts(of: asset.path) else { continue }
            if members[parts.key] == nil {
                order.append(parts.key)
                names[parts.key] = parts.name
            }
            guard members[parts.key]?.contains(where: { $0.label == parts.label }) != true
            else { continue }
            members[parts.key, default: []].append((parts.label, asset))
        }
        let rank = { (label: String) in DCPAudioRouting.stemLabelOrder.firstIndex(of: label) ?? .max }
        return order.compactMap { key in
            guard let list = members[key], list.count > 1 else { return nil }
            return DCPStemGroup(
                key: key,
                name: names[key] ?? key,
                layout: DCPAudioRouting.soundfieldGroup(forStemLabels: Set(list.map(\.label))),
                assets: list.sorted { rank($0.label) < rank($1.label) }.map(\.asset))
        }
    }
}

// MARK: - One import, one sound asset
//
// Import Audio used to save a project-wide routing that the export then wrote
// into EVERY reel with no sound of its own — so routing the opening's stems to
// reel 1 put them on reel 2 as well. An import is one sound asset now: its
// routed channels are wrapped into a sound track file at import, the file goes
// into Assets, and the operator places it on the reels it belongs to. Nothing
// reaches a reel on its own.

/// What wrapping one imported sound needs: the channels in the order the file
/// carries them, its labels and its length. Asked of the project because the
/// layout answers (container width, MCA labels, ChannelAssignment) are the ones
/// the export gives — a second derivation is how a CPL and its track file end
/// up describing different layouts.
public struct DCPSoundWrapPlan {
    /// One entry per container channel, in container order; nil source = silence.
    public var channels: [DCPChannelAssignment]
    public var editRateNum: Int
    public var editRateDen: Int
    /// The shortest source's length, in edit units — a short source is never padded.
    public var durationFrames: Int
    public var mcaConfig: String?
    public var channelConfig: DCPChannelAssignmentConfig?
    public var interOpLabels: Bool
    /// The stems' shared name ("…_A01"), or the file's own.
    public var mixName: String
    public var suggestedFileName: String
    /// What the asset is called in the Bin: "…_A01 — 5.1".
    public var assetName: String
}

extension DCPProject {

    /// Nil when the routing names no source, or no source's length is known.
    public func soundWrapPlan(for routing: DCPAudioRouting,
                              editRateNum: Int, editRateDen: Int = 1) -> DCPSoundWrapPlan? {
        guard routing.hasAssignedSources, editRateNum > 0, editRateDen > 0 else { return nil }
        let seconds = routing.assignments.values
            .filter { $0.sourcePath != nil && !$0.isSilence }
            .compactMap(\.sourceDurationSeconds)
            .min()
        guard let seconds, seconds > 0 else { return nil }
        let frames = Int(seconds * Double(editRateNum) / Double(editRateDen) + 1e-6)
        guard frames > 0 else { return nil }
        let mca = DCPAudioRouting.exportConfig(routing: routing, profile: profile)
        let files = routing.sourceFiles()
        let mix = DCPAudioRouting.stemSetName(of: files)
            ?? files.first?.deletingPathExtension().lastPathComponent
            ?? "Sound"
        return DCPSoundWrapPlan(
            channels: routing.containerChannels(for: profile),
            editRateNum: editRateNum,
            editRateDen: editRateDen,
            durationFrames: frames,
            mcaConfig: mca,
            channelConfig: DCPAudioRouting.channelAssignmentConfig(
                routing: routing, profile: profile,
                labelled: mca != nil, assignment: effectiveSoundChannelAssignment),
            interOpLabels: profile.standard == .interop,
            mixName: mix,
            suggestedFileName: "\(mix)_\(routing.soundfieldGroup.rawValue).mxf",
            assetName: "\(mix) — \(routing.soundfieldGroup.displayName)")
    }
}
