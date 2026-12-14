import Foundation
import AlphaSubCore
import AlphaSubDCPNaming
import AlphaSubDCPRead
import AlphaSubDCPWrite

// MARK: - How a reel's subtitle travels into the package being written
//
// A reel's subtitle slot has three sources — a project track, a file the
// composition references (what an imported package's own subtitle is), or
// nothing. The first and the last are simple. The second is not, because a
// file can only ship AS IT IS in a package of its own standard:
//
//   * a SMPTE 429-5 MXF goes into a SMPTE package (the writer rewraps it);
//   * a bare InterOp XML is not an MXF at all, and the writer has no way to
//     place one verbatim;
//   * and neither can cross to the other standard without being converted.
//
// Both Request builders used to hand every referenced file to the writer as
// `passthrough(mxf:)` (the authoring panel) or drop it (the planner). The
// writer skips a passthrough in an InterOp package, so re-exporting an
// imported InterOp DCP ended "QC passed" with its subtitles gone, under a
// warning that called an InterOp XML "a referenced subtitle MXF". Sent to a
// SMPTE package, the same XML was shipped under an `.mxf` name.
//
// The import already parsed that file into a project track (the source whose
// `sourceAssetPath` names it). When the file cannot travel as it is, that
// track is what ships — the same cues, written in the target standard — and
// when there is no such track the export says so before anything is written.
// One rule, asked by both builders, for the reason `subtitleTiming` is one.

public enum DCPReelSubtitleCarriage {

    public enum Decision: Equatable, Sendable {
        /// The reel carries no subtitle.
        case absent
        /// Authored from a project track — the reel names it.
        case projectTrack(UUID)
        /// A SMPTE subtitle MXF into a SMPTE package: shipped by the writer's
        /// rewrap, document and fonts untouched.
        case passthroughMXF(path: String)
        /// The referenced file cannot ship as it is, so the track the import
        /// parsed out of it is written instead. `converted` is true when that
        /// changes the standard (MXF → InterOp XML or the reverse), which is
        /// worth saying; an InterOp XML written again as InterOp XML is not.
        case importedTrack(UUID, assetPath: String, converted: Bool)
        /// The referenced file cannot ship as it is and nothing was parsed
        /// out of it: the reel would leave without its subtitle.
        case undeliverable(assetPath: String, assetIsMXF: Bool)
    }

    /// - Parameter loadedTrackIDs: the sources whose cues are in memory. A
    ///   source without them cannot be written, whatever the project says.
    public static func decide(reel: DCPReel,
                              of composition: DCPComposition,
                              in project: DCPProject,
                              standard: DCPStandard,
                              loadedTrackIDs: Set<UUID>) -> Decision {
        guard let slot = reel.subtitle else { return .absent }
        switch slot.subtitleSource {
        case .unset:
            return .absent
        case .projectTrack(let id):
            return .projectTrack(id)
        case .file(let path):
            let isMXF = isMXF(atPath: path)
            if isMXF, standard == .smpte { return .passthroughMXF(path: path) }
            if let source = parsedSource(forAssetAt: path, of: composition, in: project),
               loadedTrackIDs.contains(source.id) {
                // MXF here means the target is InterOp; XML into SMPTE is the
                // other crossing. XML into InterOp stays in its standard.
                return .importedTrack(source.id, assetPath: path,
                                      converted: isMXF || standard == .smpte)
            }
            return .undeliverable(assetPath: path, assetIsMXF: isMXF)
        }
    }

    /// Whether the file is an MXF: its first four bytes when it can be read
    /// (the SMPTE universal-label prefix every KLV file opens with), its
    /// extension when it cannot — a project opened away from its package.
    public static func isMXF(atPath path: String) -> Bool {
        if let handle = FileHandle(forReadingAtPath: path) {
            defer { try? handle.close() }
            if let head = try? handle.read(upToCount: 4), head.count == 4 {
                return head == Data([0x06, 0x0E, 0x2B, 0x34])
            }
        }
        return (path as NSString).pathExtension.lowercased() == "mxf"
    }

    /// The project source the import parsed out of the file at `path`.
    ///
    /// By the path the reader recorded. A project saved before that field
    /// existed has none, so a single-reel composition falls back to the one
    /// embedded, composition-time source that belongs to it — which is what a
    /// single-reel import produces. Anything less certain answers nil: the
    /// wrong track written into a reel is worse than a refusal.
    ///
    /// Two CPLs of one package can name the same subtitle asset. The reader
    /// parses it once per CPL, so two sources record the one path, and the
    /// slot's own composition's source is the one meant: it is the one the
    /// viewer draws over that CPL, and the one the Reformat tab calls that
    /// reel's. Taking the first match gave both reels to the first CPL's
    /// source — harmless while the two were copies of each other, but once
    /// the first is reformatted the second CPL was written from cues nobody
    /// had changed for it. With no source of its own (a duplicated CPL, a
    /// file from the Assets) the first match stands, as before.
    ///
    /// `SubtitleReformatTarget` asks this same function, so "which track came
    /// out of this file" has one answer for the tab and for the export.
    public static func parsedSource(forAssetAt path: String,
                                    of composition: DCPComposition,
                                    in project: DCPProject) -> DCPSubtitleSource? {
        func embedded(_ source: DCPSubtitleSource) -> Bool {
            if case .embedded = source.origin { return true }
            return false
        }
        let wanted = URL(fileURLWithPath: path).standardizedFileURL.path
        let matching = project.subtitleSources.filter { source in
            guard embedded(source), let recorded = source.sourceAssetPath else { return false }
            return URL(fileURLWithPath: recorded).standardizedFileURL.path == wanted
        }
        if let own = matching.first(where: { $0.compositionID == composition.uuid }) { return own }
        if let exact = matching.first { return exact }
        guard composition.reels.count == 1 else { return nil }
        let candidates = project.subtitleSources.filter { source in
            guard case .compositionTime = source.binding else { return false }
            return embedded(source) && source.sourceAssetPath == nil
                && source.compositionID == composition.uuid
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    /// The font an InterOp subtitle XML was delivered with: the file its
    /// `LoadFont` names, beside it. The re-written asset then carries the
    /// typeface the package arrived with rather than whichever the system
    /// offers. Nil for an MXF (its font is inside it) or when nothing is found.
    public static func ownFont(forAssetAt path: String) -> Data? {
        guard !isMXF(atPath: path) else { return nil }
        let url = URL(fileURLWithPath: path)
        let folder = url.deletingLastPathComponent()
        guard let data = try? Data(contentsOf: url) else { return nil }
        // Only the head: LoadFont precedes the cues, and a feature's XML is
        // megabytes of them.
        let head = String(decoding: data.prefix(16_384), as: UTF8.self)
        guard let range = head.range(of: #"<LoadFont[^>]*\bURI\s*=\s*"([^"]+)""#,
                                     options: .regularExpression) else { return nil }
        let tag = String(head[range])
        guard let open = tag.range(of: #"URI\s*=\s*""#, options: .regularExpression) else { return nil }
        let uri = String(tag[open.upperBound...].dropLast())
        // A bare file name, relative to the XML. Nothing outside its folder.
        let name = ((uri.removingPercentEncoding ?? uri) as NSString).lastPathComponent
        guard !name.isEmpty else { return nil }
        return try? Data(contentsOf: folder.appendingPathComponent(name))
    }

    // MARK: What to say

    /// The note for a subtitle that changed standard on the way out.
    public static func conversionWarning(compositionTitle: String, reelIndex: Int,
                                         assetIsMXF: Bool) -> String {
        let reel = "\(reelIndex + 1)"
        return assetIsMXF
            ? String(localized: "“\(compositionTitle)” reel \(reel): the imported subtitle was written again from its cues, because an InterOp package cannot carry a SMPTE subtitle MXF as it is.")
            : String(localized: "“\(compositionTitle)” reel \(reel): the imported subtitle was written again from its cues, because a SMPTE package cannot carry an InterOp subtitle XML as it is.")
    }

    /// Why a reel would leave without its subtitle. Names the asset for what
    /// it is — the message this replaces called an InterOp XML an MXF.
    public static func undeliverableMessage(compositionTitle: String, reelIndex: Int,
                                            assetIsMXF: Bool, standard: DCPStandard) -> String {
        let reel = "\(reelIndex + 1)"
        if assetIsMXF {
            return String(localized: "“\(compositionTitle)” reel \(reel): its subtitle is a SMPTE MXF that could not be read, and an InterOp package cannot carry it as it is. Export as SMPTE, or assign a project track to the reel.")
        }
        if standard == .smpte {
            return String(localized: "“\(compositionTitle)” reel \(reel): its subtitle is an InterOp XML that could not be read, and a SMPTE package cannot carry it as it is. Export as InterOp, or assign a project track to the reel.")
        }
        return String(localized: "“\(compositionTitle)” reel \(reel): its InterOp subtitle XML could not be read, so it cannot be written into the new package. Assign a project track to the reel.")
    }
}
