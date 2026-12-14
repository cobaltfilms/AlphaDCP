import Foundation
import AlphaSubCore

// MARK: - Subtitle sources
//
// A DCP project references subtitle content from three places: embedded in the
// project archive, an external file re-read on open, or a pre-wrapped MXF passed
// through untouched. The combined app modelled all of this as `[Track]` on the
// subtitle document, which forced the mastering tool to carry a full subtitle
// editor's data model and left the reel binding in string metadata.

public struct DCPSubtitleSource: Identifiable, Codable, Sendable, Equatable {

    /// Seeded from the originating `Track.id` when migrating a legacy project,
    /// so `DCPAssetRef.sourceTrackID` keeps resolving without rewriting any
    /// composition JSON.
    public var id: UUID

    public var name: String

    /// BCP-47 tag. The DCNC balise and the CPL `<Language>` are derived from it
    /// via `AlphaSubDCPNaming`, never stored twice.
    public var language: String

    public var origin: Origin

    public var binding: Binding

    /// Appearance, replacing the ten `dcp_font_*` metadata keys.
    public var style: DCPSubtitleStyle

    /// Cached so the reel editor can label a row "(FR · 412 cues)" without
    /// loading and parsing the underlying file.
    public var cachedCueCount: Int

    /// Which format this source came from — `Track.formatOrigin`, e.g.
    /// "dcp_smpte", "dcp_interop", "srt".
    ///
    /// Optional so projects written before this field existed still decode.
    /// Kept on the source rather than looked up from the track, because the
    /// sidebar lists sources whose tracks may not be loaded.
    public var sourceFormat: String?

    /// Which CPL this source was imported from.
    ///
    /// A subtitle parsed out of an imported package belongs to a composition,
    /// but nothing recorded which one: the reel's `sourceTrackID` stays nil
    /// because setting it would make the export planner regenerate the reel's
    /// subtitle from these cues instead of shipping the package's own asset
    /// verbatim — the silent alteration this codebase exists to prevent. So
    /// the association lives here.
    ///
    /// It was added for display — the player overlay and the timeline's cue
    /// bars read it to draw a CPL's own cues — and it is no longer display
    /// only. Two CPLs of one package can name the same subtitle file; the
    /// reader parses it once per CPL, and
    /// `DCPReelSubtitleCarriage.parsedSource(forAssetAt:of:in:)` then prefers
    /// the source whose `compositionID` is the slot's composition. So this
    /// field decides which track an export writes into a file slot whenever
    /// the file cannot ship as it is, and `SubtitleReformatTarget` relies on
    /// the same answer to say which subtitle a reel carries and which reels a
    /// reformat reaches. Changing it re-points what a reel delivers: it is
    /// not a label.
    ///
    /// Optional so projects written before this field existed still decode.
    public var compositionID: UUID?

    /// The file these cues were READ from — a 429-5 subtitle MXF or a bare
    /// timed-text XML — when there was one.
    ///
    /// Tooling only: "Unwrap Essence" and "Reveal in Finder" need to know
    /// which file on disk a source came out of. It is deliberately NOT
    /// `Origin`, because `.mxf` means passthrough — the export ships that file
    /// verbatim instead of writing the (possibly edited) cues. A source parsed
    /// out of a package is `.embedded` and stays that way; this only records
    /// where it was read.
    ///
    /// Optional so projects written before this field existed still decode.
    public var sourceAssetPath: String?

    public init(id: UUID = UUID(),
                name: String,
                language: String = "",
                origin: Origin,
                binding: Binding = .compositionTime,
                style: DCPSubtitleStyle = .init(),
                cachedCueCount: Int = 0,
                sourceFormat: String? = nil,
                compositionID: UUID? = nil,
                sourceAssetPath: String? = nil) {
        self.id = id
        self.name = name
        self.language = language
        self.origin = origin
        self.binding = binding
        self.style = style
        self.cachedCueCount = cachedCueCount
        self.sourceFormat = sourceFormat
        self.compositionID = compositionID
        self.sourceAssetPath = sourceAssetPath
    }

    /// How the format reads in the sidebar: "DCP SMPTE", "DCP InterOp", "SRT".
    public var formatLabel: String? {
        guard let sourceFormat, !sourceFormat.isEmpty else { return nil }
        switch sourceFormat {
        case "dcp_smpte":   return "DCP SMPTE"
        case "dcp_interop": return "DCP InterOp"
        default:            return sourceFormat.uppercased()
        }
    }

    /// Where the cue content actually lives.
    public enum Origin: Codable, Sendable, Equatable {
        /// Stored inside the project archive at `subtitles/<uuid>.json`.
        case embedded(entry: String)
        /// An external subtitle file, re-read on open. `format` is the
        /// `FormatID` raw value so `FormatRegistry` can round-trip it.
        case file(path: String, format: String)
        /// A pre-wrapped SMPTE 429-5 timed-text MXF, passed through to the
        /// package without being parsed or re-emitted.
        case mxf(path: String)

        /// True when the content is opaque to us and must not be regenerated.
        public var isPassthrough: Bool {
            if case .mxf = self { return true }
            return false
        }

        public var path: String? {
            switch self {
            case .embedded:                return nil
            case .file(let path, _):       return path
            case .mxf(let path):           return path
            }
        }
    }

    /// How this source maps onto the composition timeline.
    ///
    /// Replaces `Track.metadata["dcp_reel_local"]` + `["dcp_reel_index"]` +
    /// `["dcp_reel_cpl"]`. Making it an enum removes the previously-possible
    /// invalid states — reel-local with no index, or an index with no CPL.
    public enum Binding: Codable, Sendable, Equatable {
        /// Cue times are composition-relative; the exporter slices per reel.
        case compositionTime
        /// Cue times are already relative to one reel's start.
        case reelLocal(compositionID: UUID, reelIndex: Int)

        public var compositionID: UUID? {
            if case .reelLocal(let id, _) = self { return id }
            return nil
        }

        public var reelIndex: Int? {
            if case .reelLocal(_, let index) = self { return index }
            return nil
        }
    }
}

// MARK: - Where the cues came from

extension DCPSubtitleSource {

    /// The subtitle MXF this source can be unwrapped back into its parts —
    /// the ST 428-7 XML, its fonts and its PNGs — or nil when there is none
    /// on disk.
    ///
    /// Three places are asked, in order of how directly they name the file:
    /// a passthrough or external `Origin`, the path recorded when the cues
    /// were read (`sourceAssetPath`), and finally the reel slot still
    /// referencing the packaged asset. The last one matters because a
    /// package's subtitle can be re-pointed at the parsed track on import,
    /// which is what drops the file reference from the composition.
    ///
    /// The file must still exist: offering to unwrap a package that has since
    /// been moved or unmounted would only fail later, in a sheet.
    public func unwrappableMXF(in project: DCPProject?,
                               fileManager: FileManager = .default) -> URL? {
        var candidates: [String] = []
        if let path = origin.path { candidates.append(path) }
        if let sourceAssetPath { candidates.append(sourceAssetPath) }
        for composition in project?.compositions ?? [] {
            for (index, reel) in composition.reels.enumerated() {
                guard let subtitle = reel.subtitle,
                      let path = subtitle.filePath else { continue }
                // Only a slot that provably belongs to THIS source. A reel
                // whose slot names some other track's file is not an answer to
                // "unwrap this subtitle" — it would hand back the wrong reel's
                // essence, which is worse than offering nothing.
                let namesThisSource = subtitle.sourceTrackID == id
                let isThisSourcesReel = binding.compositionID == composition.uuid
                    && binding.reelIndex == index
                // The single-reel import path leaves the packaged file in the
                // slot and never stamps a track id on it; there is exactly one
                // subtitle in that composition, so the source that came out of
                // it is unambiguous.
                let isOnlySubtitleOfItsComposition = subtitle.sourceTrackID == nil
                    && compositionID == composition.uuid
                    && composition.reels.filter { $0.subtitle?.filePath != nil }.count == 1
                guard namesThisSource || isThisSourcesReel
                        || isOnlySubtitleOfItsComposition else { continue }
                candidates.append(path)
            }
        }
        return candidates.lazy.compactMap {
            Self.existingMXF($0, fileManager: fileManager)
        }.first
    }

    private static func existingMXF(_ path: String,
                                    fileManager: FileManager) -> URL? {
        guard !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: path)
        guard url.pathExtension.lowercased() == "mxf",
              fileManager.fileExists(atPath: url.path) else { return nil }
        return url
    }
}
