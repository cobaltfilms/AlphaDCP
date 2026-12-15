import Foundation
import AlphaSubCore
import AlphaSubDCPNaming
import AlphaSubDCPRead

// MARK: - The MainSubtitleLanguageList a CPL is written with
//
// ST 429-16 §5.4.2.14: the first item of MainSubtitleLanguageList is the main
// subtitle language. The writer takes it from the subtitle the CPL actually
// carries — the first reel whose subtitle states a language — and appends the
// languages the composition adds (`additionalSubtitleLanguages`).
//
// The Metadata tab used to show a stored list instead, `mainSubtitleLanguages`,
// which only an imported package fills and which the export deliberately never
// writes (a replaced subtitle's old language would come back beside the new
// one). So a track added to a new project left the field empty while the CPL
// said "fr", and a language typed there went nowhere (#43). This is the one
// answer both read, worked out the way the planner builds each reel's subtitle.

public struct DCPSubtitleLanguageList: Equatable, Sendable {

    /// Where the main language comes from.
    public enum Origin: Equatable, Sendable {
        /// No reel of the composition carries a subtitle: the element is left
        /// out, and so are the added languages.
        case noSubtitles
        /// The project subtitle track of that name.
        case track(name: String)
        /// The subtitle file the reel references, or the composition's own
        /// language when the file states none.
        case subtitleFile
        /// The CPL carries a subtitle, but nothing states its language.
        case unknown
    }

    /// BCP-47 tag of the main subtitle language, nil when nothing states one.
    public var main: String?
    public var origin: Origin
    /// The tags the element will hold, in order; empty means it is left out.
    public var written: [String]
    /// The main language an export from the Export window writes, when it is
    /// not `main`. The planner gives a passthrough reel that states no
    /// language the name's, reel by reel, and the writer takes the first reel
    /// that has one: with reel 1 untagged, reel 2 `fr-BE` and the name FR, an
    /// export writes `fr` where Update DCP (and `main`) say `fr-BE`. The
    /// export is left as it is; the tab says so.
    public var exportMain: String? = nil

    /// The list `composition`'s CPL will carry.
    ///
    /// - Parameter tracks: the subtitle tracks whose cues are in memory — the
    ///   same dictionary the planner is given. A source without its cues is
    ///   not written, so it states nothing here either.
    public static func resolve(for composition: DCPComposition,
                               in project: DCPProject,
                               tracks: [UUID: Track]) -> DCPSubtitleLanguageList {
        resolve(for: composition, in: project,
                trackLanguages: tracks.mapValues { $0.language.rawValue })
    }

    /// The same, from the languages of the loaded tracks alone — what the
    /// Metadata tab hands a background task (`Track` is not `Sendable`).
    ///
    /// Opens the first bytes of each referenced subtitle file (whether it is
    /// an MXF decides how it travels), so not on the main thread at redraw.
    public static func resolve(for composition: DCPComposition,
                               in project: DCPProject,
                               trackLanguages: [UUID: String]) -> DCPSubtitleLanguageList {
        let metadata = project.cplMetadata(for: composition.uuid)
        let loaded = Set(trackLanguages.keys)
        var carriesSubtitle = false
        // The first reel whose subtitle states its own language wins; the
        // name's language only when no reel states one (#43: a first
        // reel without a tag put the name's `fr` before reel 2's `fr-BE`).
        var firstOwn: (tag: String, origin: Origin)?
        // The export's order: each reel's own tag or the name's, first wins.
        var firstAny: (tag: String, origin: Origin)?

        for reel in composition.reels {
            guard let slot = reel.subtitle else { continue }
            var language: String?
            var fallback: String?
            var reelOrigin: Origin = .subtitleFile
            switch DCPReelSubtitleCarriage.decide(reel: reel, of: composition, in: project,
                                                  standard: project.standard,
                                                  loadedTrackIDs: loaded) {
            case .absent, .undeliverable:
                continue
            case .passthroughMXF:
                // The asset's own tag; DCPExportPlanner.reelSubtitles falls
                // back to the composition's language (from its DCNC name).
                language = slot.language
                fallback = composition.language.flatMap { ISDCFLanguageTable.bcp47(forDCNCTag: $0) }
            case .projectTrack(let id), .importedTrack(let id, _, _):
                guard let source = project.subtitleSource(id) else { continue }
                reelOrigin = .track(name: source.name)
                if case .mxf = source.origin {
                    language = source.language
                } else {
                    guard let trackLanguage = trackLanguages[id] else { continue }
                    language = trackLanguage
                }
            }
            carriesSubtitle = true
            let own = language?.trimmingCharacters(in: .whitespaces) ?? ""
            let named = fallback?.trimmingCharacters(in: .whitespaces) ?? ""
            if firstOwn == nil, !own.isEmpty { firstOwn = (own, reelOrigin) }
            if firstAny == nil, !(own.isEmpty && named.isEmpty) {
                firstAny = (own.isEmpty ? named : own, reelOrigin)
            }
            if firstOwn != nil { break }
        }
        let main = (firstOwn ?? firstAny)?.tag
        let origin = (firstOwn ?? firstAny)?.origin ?? .unknown

        guard carriesSubtitle else {
            return DCPSubtitleLanguageList(main: nil, origin: .noSubtitles, written: [])
        }
        // DCPPackageWriter.compositionMetadataAsset: the track's language
        // first, then the added ones — each once, whatever its case.
        var written: [String] = []
        for language in [main].compactMap({ $0 }) + metadata.additionalSubtitleLanguages {
            let tag = language.trimmingCharacters(in: .whitespaces)
            guard !tag.isEmpty,
                  !written.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame })
            else { continue }
            written.append(tag)
        }
        return DCPSubtitleLanguageList(main: main, origin: main == nil ? .unknown : origin,
                                       written: written,
                                       exportMain: firstAny?.tag == main ? nil : firstAny?.tag)
    }
}

extension DCPSubtitleLanguageList {

    /// The main subtitle language Update DCP writes into a package's rebuilt
    /// CPL: the one an export of the same project writes and the Metadata tab
    /// shows. It used to be the reel asset's own tag only, so a package whose
    /// MainSubtitle states no language and whose name says FR was updated
    /// without "fr" while the tab announced it.
    ///
    /// An update keeps every asset where it is, so a reel an export could not
    /// carry (`undeliverable`) still has its subtitle; its own tag is the last
    /// resort, as before.
    public static func mainLanguageForUpdate(of composition: DCPComposition,
                                             in project: DCPProject,
                                             tracks: [UUID: Track]) -> String? {
        resolve(for: composition, in: project, tracks: tracks).main
            ?? composition.reels.compactMap { $0.subtitle?.language }.first
    }
}
