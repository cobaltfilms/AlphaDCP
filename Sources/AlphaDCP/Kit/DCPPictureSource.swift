import Foundation
import CoreGraphics
import AlphaSubDCPRead
import AlphaSubColor
import AlphaSubJ2K

// MARK: - A video file linked into the composition as picture
//
// The picture counterpart of DCPSoundSource: the file stays what it is, the
// project records how it is to be read — its colour, the part of it that is
// the picture, the DCI shape it becomes, what to do about its frame rate —
// and nothing is encoded until the DCP is exported. Then each reel it is on
// gets a JPEG 2000 track file for exactly its span (DCPSourceMaterializer).
//
// Because nothing has been encoded, every one of those decisions can still be
// changed after import: re-opening the settings changes what the next export
// makes, and costs nothing now.

public struct DCPPictureSource: Identifiable, Codable, Sendable, Equatable {

    /// What to do when the video's rate is not the composition's.
    public enum RateHandling: String, Codable, Sendable, CaseIterable {
        /// Keep every frame and play them at the composition's rate: a 23.976
        /// master plays 0.1 % fast, and its sound must be pulled to match.
        case conform
        /// Hold the running time, repeating or dropping frames.
        case resample
    }

    /// The part of the video that is the picture, in its pixels, from the top
    /// left. Whole pixels, so a project file says exactly what was cut.
    public struct Crop: Codable, Sendable, Equatable {
        public var x: Int
        public var y: Int
        public var width: Int
        public var height: Int

        public init(_ rect: CGRect) {
            x = Int(rect.minX.rounded()); y = Int(rect.minY.rounded())
            width = Int(rect.width.rounded()); height = Int(rect.height.rounded())
        }

        public var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    }

    public var id: UUID
    public var name: String
    public var path: String
    public var sourceWidth: Int
    public var sourceHeight: Int
    public var sourceFrameRate: Double
    public var durationSeconds: Double
    public var container: DCIContainer
    public var aspect: DCIAspect
    public var colorSpace: ColorSpace
    public var adaptation: ChromaticAdaptation
    public var rateHandling: RateHandling
    public var crop: Crop?

    public init(id: UUID = UUID(), name: String, path: String,
                sourceWidth: Int, sourceHeight: Int, sourceFrameRate: Double, durationSeconds: Double,
                container: DCIContainer, aspect: DCIAspect,
                colorSpace: ColorSpace, adaptation: ChromaticAdaptation,
                rateHandling: RateHandling, crop: Crop?) {
        self.id = id
        self.name = name
        self.path = path
        self.sourceWidth = sourceWidth
        self.sourceHeight = sourceHeight
        self.sourceFrameRate = sourceFrameRate
        self.durationSeconds = durationSeconds
        self.container = container
        self.aspect = aspect
        self.colorSpace = colorSpace
        self.adaptation = adaptation
        self.rateHandling = rateHandling
        self.crop = crop
    }

    /// How many picture frames the video makes at a composition's rate.
    public func frameCount(atRate rate: Int) -> Int {
        switch rateHandling {
        case .conform: return max(0, Int((durationSeconds * sourceFrameRate).rounded()))
        case .resample: return max(0, Int((durationSeconds * Double(rate)).rounded()))
        }
    }

    /// The source frame shown at output frame `index`: the same frame when
    /// conforming (every source frame kept, played at the composition's rate),
    /// the frame on screen at that moment when resampling — the transcoder's
    /// two rules. Playback and credits detection both ask here, so the frame
    /// one shows and the frame the other measures cannot disagree.
    public static func sourceFrame(forOutputFrame index: Int, targetFPS: Double, sourceFPS: Double,
                                   rateHandling: RateHandling) -> Int {
        rateHandling == .conform ? index : Int(Double(index) / targetFPS * sourceFPS + 1e-6)
    }

    /// The DCI profile it is encoded to at `rate` — nil when DCI does not
    /// allow that rate.
    public func profile(rate: Int) -> DCIProfile? {
        guard let dci = DCIFrameRate(rawValue: rate) else { return nil }
        return DCIProfile(container: container, aspect: aspect, frameRate: dci)
    }

    /// The slot reference for one reel: this video from its start, windowed to
    /// the reel when the reel already has a length. It states its geometry and
    /// rate, because a MainPicture without FrameRate and ScreenAspectRatio is
    /// schema-invalid (ST 429-7) whatever the essence turns out to be.
    public func assetRef(editRateNum: Int, editRateDen: Int, reelDuration: Int) -> DCPAssetRef {
        let frames = frameCount(atRate: editRateNum / max(editRateDen, 1))
        var ref = DCPAssetRef(kind: .picture,
                              editRateNum: editRateNum, editRateDen: editRateDen,
                              intrinsicDuration: frames, entryPoint: 0,
                              duration: reelDuration > 0 ? min(frames, reelDuration) : frames,
                              annotation: name)
        ref.sourceTrackID = id
        let size = aspect.size(in: container)
        ref.aspectRaw = "\(size.width) \(size.height)"
        ref.frameRateRaw = "\(editRateNum) \(editRateDen)"
        return ref
    }
}

extension DCPReel {
    /// The picture source this reel's picture slot names, if it names one.
    public var pictureSourceID: UUID? { picture?.sourceTrackID }
}


// MARK: - The picture data rate

public extension DCPProject {
    /// The rate the export window shows, in Mb/s: the chosen one, or what
    /// "none chosen" makes of the linked pictures an export would encode —
    /// those on the reels of the first CPL, whose picture every CPL of an
    /// export shares (`DCPSharedEssence`), or all of them while none is
    /// placed yet — the 4K rate as soon as one of them is 4K. With both on
    /// reels, each picture is still made at its own container's rate
    /// (`pictureMbps(for:)`); the window says so in words.
    ///
    /// A 4K video that no export would encode does not count — left in
    /// Assets on no reel (it made a 2K project show 245 while its one
    /// picture was encoded at 110: seen on screen, 2026-12-30), or on the
    /// reels of another CPL.
    var shownPictureBitRateMbps: Int {
        let sources = pictureSources ?? []
        let placed = Set(compositions.first?.reels.compactMap(\.pictureSourceID) ?? [])
        let onReels = sources.filter { placed.contains($0.id) }
        let has4K = (onReels.isEmpty ? sources : onReels).contains { $0.container == .k4 }
        return packaging.pictureMbps(for: has4K ? .k4 : .k2)
    }

    /// True while no rate was chosen in a project whose default follows the
    /// container: what the window's second sentence is shown for.
    var pictureBitRateIsTheContainersDefault: Bool {
        packaging.pictureBitRateMbps == nil && packaging.pictureBitRateFollowsContainer == true
    }
}
