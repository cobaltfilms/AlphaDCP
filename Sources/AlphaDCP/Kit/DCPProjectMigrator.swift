import Foundation
import AlphaSubCore
import AlphaSubDCPNaming
import AlphaSubDCPRead

// MARK: - Legacy project migration
//
// Converts a 1.5.x `SubtitleDocument` — where DCP state lived in
// `featureMetadata["dcp_reel_contexts"]` and a scatter of `Track.metadata`
// strings — into a first-class `DCPProject`.
//
// Two invariants govern everything here:
//
//   1. **The source document is never modified.** Migration writes a new
//      `.alphadcp` beside the `.alphasub`; the original stays openable in 1.5.x
//      and in AlphaSub 1.6. `featureMetadata` is explicitly documented as
//      round-tripped opaquely, which is what makes that safe.
//
//   2. **Identity is preserved.** `DCPSubtitleSource.id` is seeded from the
//      originating `Track.id`, because `DCPAssetRef.sourceTrackID` already
//      points at it. Keeping the UUID means the composition JSON migrates
//      *unchanged* — no rewriting of asset references, and no chance of
//      silently orphaning a reel's subtitle slot.

public enum DCPProjectMigrator {

    /// Metadata keys that carried the reel binding in 1.5.x. They are consumed
    /// into `DCPSubtitleSource.Binding` and must not survive onto the migrated
    /// track, or two sources of truth would disagree.
    public enum LegacyKey {
        public static let reelLocal   = "dcp_reel_local"
        public static let reelIndex   = "dcp_reel_index"
        public static let reelCPL     = "dcp_reel_cpl"
        public static let all: [String] = [reelLocal, reelIndex, reelCPL]
    }

    /// The `featureMetadata` slots the combined app used.
    public enum LegacyFeatureKey {
        /// Single composition (mirrors the first entry of the set).
        public static let composition = "dcp_reel_context"
        /// The whole composition set — one entry per CPL.
        public static let compositionSet = "dcp_reel_contexts"
    }

    public struct Result: Sendable {
        public var project: DCPProject
        /// Cue content for each `.embedded` source, keyed by source id.
        public var tracks: [UUID: Track]
        /// Human-readable notes about anything that could not be carried over
        /// exactly. Surfaced to the user rather than swallowed.
        public var warnings: [String]
    }

    /// True when a document carries DCP authoring state worth migrating.
    public static func containsDCPState(_ document: SubtitleDocument) -> Bool {
        !compositions(in: document).isEmpty
    }

    /// Decode the compositions a legacy document carries, preferring the
    /// multi-CPL set and falling back to the singular key.
    public static func compositions(in document: SubtitleDocument) -> [DCPComposition] {
        guard let feature = document.featureMetadata else { return [] }
        let decoder = JSONDecoder()
        if let data = feature[LegacyFeatureKey.compositionSet],
           let set = try? decoder.decode([DCPComposition].self, from: data),
           !set.isEmpty {
            return set
        }
        if let data = feature[LegacyFeatureKey.composition],
           let one = try? decoder.decode(DCPComposition.self, from: data) {
            return [one]
        }
        return []
    }

    /// Build a `DCPProject` from a legacy document.
    ///
    /// - Parameters:
    ///   - document: the decoded `.alphasub`. Not mutated.
    ///   - title: project name, usually the source file's base name.
    public static func migrate(_ document: SubtitleDocument, title: String) -> Result {
        var warnings: [String] = []
        let comps = compositions(in: document)

        if comps.isEmpty {
            warnings.append("No DCP composition data found; the project was created empty.")
        }

        // The package standard is one-per-package. Legacy documents stored it
        // per composition, so disagreement is possible in principle — take the
        // first and say so rather than silently picking one.
        let standard = comps.first?.standard ?? .smpte
        if let mixed = comps.first(where: { $0.standard != standard }) {
            warnings.append(
                "Compositions disagreed on the DCP standard (found both "
                + "\(standard.displayName) and \(mixed.standard.displayName)); "
                + "\(standard.displayName) was used for the whole package.")
        }

        // Every track becomes a source, keeping its UUID so existing
        // DCPAssetRef.sourceTrackID references keep resolving.
        var sources: [DCPSubtitleSource] = []
        var tracks: [UUID: Track] = [:]

        for track in document.tracks {
            let binding = self.binding(from: track, knownCompositions: comps, warnings: &warnings)

            var cleaned = track
            for key in LegacyKey.all { cleaned.metadata.removeValue(forKey: key) }

            let source = DCPSubtitleSource(
                id: track.id,
                name: track.name,
                language: track.language.rawValue,
                origin: .embedded(entry: "subtitles/\(track.id.uuidString).json"),
                binding: binding,
                style: DCPSubtitleStyle.extract(from: track),
                cachedCueCount: track.subtitles.count)

            sources.append(source)
            tracks[track.id] = cleaned
        }

        // Sanity-check that every authored subtitle slot still resolves. A
        // dangling reference means the reel would export empty, which is much
        // better caught here than at a lab.
        let sourceIDs = Set(sources.map(\.id))
        for (index, comp) in comps.enumerated() {
            for (reelIndex, reel) in comp.reels.enumerated() {
                guard let sub = reel.subtitle, let refID = sub.sourceTrackID else { continue }
                if !sourceIDs.contains(refID) {
                    warnings.append(
                        "CPL \(index + 1), reel \(reelIndex + 1) referenced a subtitle track "
                        + "that is not in the project; that reel will export without subtitles.")
                }
            }
        }

        var project = DCPProject(
            title: title,
            standard: standard,
            compositions: comps,
            subtitleSources: sources)

        // Seed CPL metadata from whatever the composition already knew, so the
        // metadata editor opens populated rather than blank.
        if let first = comps.first {
            project.cplMetadata.contentTitleText = first.title.isEmpty ? nil : first.title
            project.cplMetadata.annotationText = first.title.isEmpty ? nil : first.title
            project.cplMetadata.contentKind = first.contentKind
            project.cplMetadata.mainSubtitleLanguages =
                comps.compactMap(\.language).filter { $0 != "XX" }
            project.sourcePackagePath = first.packagePath
        }

        return Result(project: project, tracks: tracks, warnings: warnings)
    }

    // MARK: Binding

    /// Recover the reel binding from the three legacy metadata strings.
    ///
    /// Tolerant by design: a partially-written binding (reel-local flag with no
    /// index, or an index naming a CPL that no longer exists) degrades to
    /// composition time with a warning, rather than producing a binding that
    /// points nowhere. Silently dropping cues is the failure mode to avoid.
    static func binding(from track: Track,
                        knownCompositions: [DCPComposition],
                        warnings: inout [String]) -> DCPSubtitleSource.Binding {
        guard track.metadata[LegacyKey.reelLocal] == "1" else { return .compositionTime }

        guard let indexString = track.metadata[LegacyKey.reelIndex],
              let reelIndex = Int(indexString) else {
            warnings.append("Track “\(track.name)” was marked reel-local but had no reel index; "
                            + "it was migrated as composition-relative.")
            return .compositionTime
        }

        // The CPL id may be absent in single-composition projects, where the
        // singular featureMetadata key was used and there was only one target.
        let compositionID: UUID?
        if let raw = track.metadata[LegacyKey.reelCPL] {
            compositionID = UUID(uuidString: raw)
            if compositionID == nil {
                warnings.append("Track “\(track.name)” named an unreadable CPL id; "
                                + "it was migrated as composition-relative.")
                return .compositionTime
            }
        } else {
            compositionID = knownCompositions.count == 1 ? knownCompositions[0].uuid : nil
            if compositionID == nil {
                warnings.append("Track “\(track.name)” was reel-local but did not say which CPL, "
                                + "and the project has \(knownCompositions.count) CPLs; "
                                + "it was migrated as composition-relative.")
                return .compositionTime
            }
        }

        guard let compositionID,
              let comp = knownCompositions.first(where: { $0.uuid == compositionID }) else {
            warnings.append("Track “\(track.name)” referenced a CPL that is not in the project; "
                            + "it was migrated as composition-relative.")
            return .compositionTime
        }

        guard reelIndex >= 0, reelIndex < comp.reels.count else {
            warnings.append("Track “\(track.name)” referenced reel \(reelIndex + 1), "
                            + "but that CPL has \(comp.reels.count) reels; "
                            + "it was migrated as composition-relative.")
            return .compositionTime
        }

        return .reelLocal(compositionID: compositionID, reelIndex: reelIndex)
    }
}
