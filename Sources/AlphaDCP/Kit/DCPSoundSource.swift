import Foundation
import AlphaSubDCPRead
import AlphaSubDCPNaming

// MARK: - Sources: linked into the composition, made essence at export
//
// A reel slot names either a track file (an MXF already on disk) or a SOURCE —
// media linked into the project and turned into DCP essence only when the
// package is written. The operator imports and places; nothing is converted
// ahead of time, and nothing is placed for them.
//
// A sound source is what Import Audio routes: one or more WAVs and the channel
// layout they fill. The next kind is a picture source — a video file with its
// colour interpretation, encoded to JPEG 2000 at export — which is why the
// mechanism is written in terms of sources rather than of WAVs:
//
//   reel.sound = DCPAssetRef(kind: .sound, sourceTrackID: <source id>, …)
//                     │  entryPoint/duration say which span of the source
//                     ▼
//   DCPSourceMaterializer (right before DCPPackageWriter)
//                     │  one track file per reel, carrying the ref's own
//                     ▼  AssetUUID, for exactly that span
//   the writer copies it like any other MXF
//
// `sourceTrackID` is how a subtitle slot already names a project track; on a
// sound slot it names a sound source. Every existing reader of it looks at
// `reel.subtitle`, so the two cannot be confused.

/// WAVs and the channel routing that makes them one sound — linked into the
/// project, placed on reels, and written as a sound track file per reel at
/// export.
public struct DCPSoundSource: Identifiable, Codable, Sendable, Equatable {
    public var id: UUID
    /// "ExampleFilm_R709__2048x858_20260910_A01 — 5.1"
    public var name: String
    /// The layout and the files that fill it.
    public var routing: DCPAudioRouting
    /// The shortest source's length: a short source is never padded.
    public var durationSeconds: Double

    public init(id: UUID = UUID(), name: String, routing: DCPAudioRouting, durationSeconds: Double) {
        self.id = id
        self.name = name
        self.routing = routing
        self.durationSeconds = durationSeconds
    }

    /// A source from an Import Audio routing, named after the mix its files
    /// share. Nil when the routing names no file or no length is known.
    public init?(routing: DCPAudioRouting) {
        guard routing.hasAssignedSources,
              let seconds = routing.assignments.values
                .filter({ $0.sourcePath != nil && !$0.isSilence })
                .compactMap(\.sourceDurationSeconds).min(),
              seconds > 0 else { return nil }
        let files = routing.sourceFiles()
        let mix = DCPAudioRouting.stemSetName(of: files)
            ?? files.first?.deletingPathExtension().lastPathComponent
            ?? "Sound"
        self.init(name: "\(mix) — \(routing.soundfieldGroup.displayName)",
                  routing: routing, durationSeconds: seconds)
    }

    public var layout: DCPSoundfieldGroup { routing.soundfieldGroup }

    /// The source's length in whole edit units at a composition's rate.
    public func durationFrames(editRateNum: Int, editRateDen: Int = 1) -> Int {
        guard editRateNum > 0, editRateDen > 0 else { return 0 }
        return Int(durationSeconds * Double(editRateNum) / Double(editRateDen) + 1e-6)
    }

    /// The slot reference for one reel: this source from its start, windowed
    /// to the reel when the reel already has a length (RDD 52 §8.2 wants every
    /// track of a reel to be the same Duration).
    public func assetRef(editRateNum: Int, editRateDen: Int, reelDuration: Int) -> DCPAssetRef {
        let frames = durationFrames(editRateNum: editRateNum, editRateDen: editRateDen)
        var ref = DCPAssetRef(kind: .sound,
                              editRateNum: editRateNum, editRateDen: editRateDen,
                              intrinsicDuration: frames, entryPoint: 0,
                              duration: reelDuration > 0 ? min(frames, reelDuration) : frames,
                              annotation: name)
        ref.sourceTrackID = id
        return ref
    }
}

extension DCPReel {
    /// The sound source this reel's sound slot names, if it names one.
    public var soundSourceID: UUID? { sound?.sourceTrackID }
}

// MARK: - Where in its source a reel's sound starts

extension DCPComposition {

    /// The entry point that makes reel `index`'s linked sound carry on from
    /// the reel before it — when that reel plays the same source. One mix cut
    /// across reels, said by the operator: it used to be carried on
    /// automatically, onto reels nobody had put it on.
    public func continuationEntryPoint(forSoundOf index: Int) -> Int? {
        guard index > 0, reels.indices.contains(index),
              let id = reels[index].soundSourceID,
              let previous = reels[index - 1].sound, previous.sourceTrackID == id else { return nil }
        return previous.entryPoint + previous.duration
    }

    /// Set where reel `index`'s linked sound starts in its source, clamped so
    /// the reel's own length stays inside the source (the reel is never
    /// shortened to fit, and a source is never padded). Returns the value
    /// applied, or nil when the slot does not name a source.
    @discardableResult
    public mutating func setSoundEntryPoint(_ frames: Int, reel index: Int) -> Int? {
        guard reels.indices.contains(index), var ref = reels[index].sound,
              ref.sourceTrackID != nil else { return nil }
        let latest = max(0, ref.intrinsicDuration - ref.duration)
        ref.entryPoint = min(max(0, frames), latest)
        reels[index].sound = ref
        return ref.entryPoint
    }
}
