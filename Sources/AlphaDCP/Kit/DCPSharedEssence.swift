import Foundation
import AlphaSubDCPRead

// MARK: - The CPLs of one export share the first CPL's picture and sound
//
// An export writes ONE picture and ONE sound — the reels of the project's
// first CPL (`ExportWindowRequests.build`, `sourceComposition`) — and one CPL
// per composition over them, each with its own subtitles, markers and
// metadata. That is one film in several versions, which is what the CPL list
// was made for.
//
// A CPL built on other essence — another video, another mix, other reels —
// was written all the same, with the first CPL's picture and sound and not
// its own. With an empty first CPL it was written with none: a package of a
// CPL and a subtitle file, announced "DCP written" in green and failed by the
// validator afterwards (checked on 2026-12-30).
//
// The standards do allow a package whose CPLs each carry their own essence
// (SMPTE ST 429-2 §5.2 and §7.5.1, ST 429-8 figure 1), and the writer does
// not write one yet. Until it does, such a CPL is refused before anything is
// written (Paul, 2026-12-30).
//
// It is a rule of the EXPORT, asked by the export window, and not a finding
// on the project: a package imported for checking may hold a feature and its
// trailer, or two mixes, and be perfectly valid.

public enum DCPSharedEssence {

    public struct Mismatch: Equatable, Sendable {
        /// The CPL that would not be written as it was built.
        public var compositionID: UUID
        /// What sets it apart from the first CPL.
        public var difference: Difference
        /// The sentences for the operator.
        public var message: String
    }

    /// The first thing that sets a CPL apart from the first one. Reels are
    /// 0-based; rates are written "24/1".
    public enum Difference: Equatable, Sendable {
        case editRate(own: String, first: String)
        case reelCount(own: Int, first: Int)
        /// Another file or another source, or one of the two has none.
        case essence(reel: Int, kind: DCPAssetKind)
        case start(reel: Int, kind: DCPAssetKind, own: Int, first: Int)
        case length(reel: Int, kind: DCPAssetKind, own: Int, first: Int)
    }

    /// The compositions of `exported` that do not play, reel for reel, the
    /// picture and sound of `first` — the composition a package's essence is
    /// taken from. `first` itself, exported or not, is never one of them.
    /// `project` is where a slot's linked source is looked up.
    public static func mismatches(in exported: [DCPComposition],
                                  against first: DCPComposition,
                                  project: DCPProject) -> [Mismatch] {
        exported.compactMap { composition in
            guard composition.uuid != first.uuid,
                  let difference = difference(between: composition, and: first, project: project)
            else { return nil }
            let title = composition.title, firstTitle = first.title
            let sentences = [
                String(localized: "“\(title)” does not play the picture and sound of “\(firstTitle)”, the first CPL of this project."),
                sentence(for: difference),
                String(localized: "A package is written with the first CPL's picture and sound under every CPL, so this one would not come out as it was built. To export it, give it a project of its own, or make it the first CPL and untick or remove the others."),
            ]
            return Mismatch(compositionID: composition.uuid, difference: difference,
                            message: sentences.joined(separator: " "))
        }
    }

    /// True when `composition` has as many reels as `first` and each plays
    /// the same span of the same picture and the same sound. Subtitles are
    /// not looked at: they are what one CPL has that another has not.
    public static func sharesEssence(_ composition: DCPComposition,
                                     with first: DCPComposition,
                                     project: DCPProject) -> Bool {
        difference(between: composition, and: first, project: project) == nil
    }

    /// What sets `composition` apart from `first`, or nil when they play the
    /// same picture and sound.
    public static func difference(between composition: DCPComposition,
                                  and first: DCPComposition,
                                  project: DCPProject) -> Difference? {
        guard composition.reels.count == first.reels.count else {
            return .reelCount(own: composition.reels.count, first: first.reels.count)
        }
        for (index, (reel, firstReel)) in zip(composition.reels, first.reels).enumerated() {
            if let found = difference(reel.picture, firstReel.picture, reel: index,
                                      kind: .picture, project: project)
                ?? difference(reel.sound, firstReel.sound, reel: index,
                              kind: .sound, project: project) {
                return found
            }
        }
        // The same essence at two rates is not the same film. Asked only of
        // CPLs that hold essence: subtitle-only CPLs are the planner's to
        // warn about, as they were.
        let holdsEssence = first.reels.contains { $0.picture != nil || $0.sound != nil }
        if holdsEssence,
           composition.editRateNum * first.editRateDen != first.editRateNum * composition.editRateDen {
            return .editRate(own: "\(composition.editRateNum)/\(composition.editRateDen)",
                             first: "\(first.editRateNum)/\(first.editRateDen)")
        }
        return nil
    }

    private static func difference(_ own: DCPAssetRef?, _ first: DCPAssetRef?, reel: Int,
                                   kind: DCPAssetKind, project: DCPProject) -> Difference? {
        switch (own, first) {
        case (nil, nil):
            return nil
        case let (own?, first?):
            guard sameEssence(own, first, kind: kind, project: project) else {
                return .essence(reel: reel, kind: kind)
            }
            if own.entryPoint != first.entryPoint {
                return .start(reel: reel, kind: kind, own: own.entryPoint, first: first.entryPoint)
            }
            if own.duration != first.duration {
                return .length(reel: reel, kind: kind, own: own.duration, first: first.duration)
            }
            return nil
        default:
            return .essence(reel: reel, kind: kind)
        }
    }

    /// The same essence under two slots.
    ///
    /// A linked source by the source it names — and a file linked a second
    /// time is the same source when nothing but its id and name differs:
    /// every import makes a new source, so a second CPL filled by hand from
    /// the same video and the same mix names two of each. A track file by its
    /// asset id or, failing that, by its file: an asset the pool has no id
    /// for is given a new one each time it is placed (`DCPPoolAsset.assetRef`).
    private static func sameEssence(_ a: DCPAssetRef, _ b: DCPAssetRef,
                                    kind: DCPAssetKind, project: DCPProject) -> Bool {
        if a.sourceTrackID != nil || b.sourceTrackID != nil {
            guard let idA = a.sourceTrackID, let idB = b.sourceTrackID else { return false }
            if idA == idB { return true }
            switch kind {
            case .picture:
                guard var one = project.pictureSources?.first(where: { $0.id == idA }),
                      let other = project.pictureSources?.first(where: { $0.id == idB })
                else { return false }
                one.id = other.id
                one.name = other.name
                return one == other
            case .sound:
                guard var one = project.soundSources?.first(where: { $0.id == idA }),
                      let other = project.soundSources?.first(where: { $0.id == idB })
                else { return false }
                one.id = other.id
                one.name = other.name
                return one == other
            default:
                return false
            }
        }
        if a.uuid == b.uuid { return true }
        guard let fileA = a.filePath, let fileB = b.filePath else { return false }
        return URL(fileURLWithPath: fileA).standardizedFileURL
            == URL(fileURLWithPath: fileB).standardizedFileURL
    }

    /// One whole sentence per case and per kind: a word slotted into a
    /// sentence stays English in every translation. Numbers go in as text, so
    /// that a frame count is not grouped for the locale.
    private static func sentence(for difference: Difference) -> String {
        switch difference {
        case let .editRate(own, first):
            return String(localized: "Its edit rate is \(own), and the first CPL's is \(first).")
        case let .reelCount(own, first):
            let ownText = "\(own)", firstText = "\(first)"
            return String(localized: "It has another number of reels: \(ownText), where the first CPL has \(firstText).")
        case let .essence(reel, kind):
            let reelText = "\(reel + 1)"
            return kind == .picture
                ? String(localized: "On reel \(reelText), its picture is not the first CPL's.")
                : String(localized: "On reel \(reelText), its sound is not the first CPL's.")
        case let .start(reel, kind, own, first):
            let reelText = "\(reel + 1)", ownText = "\(own)", firstText = "\(first)"
            return kind == .picture
                ? String(localized: "On reel \(reelText), its picture starts at frame \(ownText), and the first CPL's at frame \(firstText).")
                : String(localized: "On reel \(reelText), its sound starts at frame \(ownText), and the first CPL's at frame \(firstText).")
        case let .length(reel, kind, own, first):
            let reelText = "\(reel + 1)", ownText = "\(own)", firstText = "\(first)"
            return kind == .picture
                ? String(localized: "On reel \(reelText), its picture has another length, in frames: \(ownText), where the first CPL's has \(firstText).")
                : String(localized: "On reel \(reelText), its sound has another length, in frames: \(ownText), where the first CPL's has \(firstText).")
        }
    }
}
