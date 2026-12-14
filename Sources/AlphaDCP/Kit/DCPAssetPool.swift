import Foundation
import AlphaSubDCPRead

// MARK: - Asset pool
//
// The NLE-style bin: media the user has brought into the project (picture
// MXFs, sound MXFs, subtitle files), before any of it is placed on a reel.
// `DCPComposition.reels` holds the placed refs; this holds the browsable
// pool they are drawn from. One pool asset can back several reel slots.
//
// Security rules, matching the rest of the DCP stack:
//   - No security-scoped bookmarks here — `DCPProject.bookmarks` owns those,
//     keyed by the same `path` strings stored here.
//   - No key material, ever. An encrypted asset records `isEncrypted` and the
//     `keyID` (for display and KDM matching) but nothing that could decrypt
//     the essence. `MXFProbe.Result.rawOutput` is likewise not persisted —
//     the probe dump is a debugging aid, not document state.

public struct DCPPoolAsset: Identifiable, Codable, Sendable, Equatable {
    public var id: UUID
    /// What the asset is called in this project. Seeded from the file name at
    /// import and freely renamable — a DCP's essence files are named after a
    /// UUID, which tells the operator nothing about which reel or which mix
    /// they are looking at.
    ///
    /// Cosmetic by construction: `assetRef()` does not carry it, so it reaches
    /// neither the CPL's AnnotationText nor any file written into a package.
    /// The essence on disk keeps the name it has — see `fileName`.
    public var name: String
    public var kind: DCPAssetKind
    /// Absolute path on disk.
    public var path: String
    /// Edit units per second ("24/1", "24000/1001"…).
    public var editRateNum: Int
    public var editRateDen: Int
    public var durationEditUnits: Int
    /// The MXF-internal AssetUUID, when the probe could read one.
    public var assetUUID: UUID?
    public var isEncrypted: Bool
    /// Display only — the ID of the content key a KDM would need to cover,
    /// never the key itself.
    public var keyID: UUID?
    public var language: String?
    /// The probe's essence-type string ("JPEG 2000 pictures", "PCM audio",
    /// "Timed Text"), shown in the UI for transparency.
    public var essenceTypeLabel: String

    /// Display detail carried across from the CPL's asset reference, where the
    /// package states it. Optional throughout: `MXFProbe` does not parse
    /// picture geometry or channel counts out of the essence, so for a loose
    /// file dropped into the Bin these stay nil rather than being guessed.
    /// (Extending MXFProbe to read them from asdcp-info would fill that gap.)
    public var aspectRaw: String?
    public var frameRateRaw: String?
    public var channelCount: Int?

    public init(id: UUID = UUID(),
                name: String,
                kind: DCPAssetKind,
                path: String,
                editRateNum: Int = 24,
                editRateDen: Int = 1,
                durationEditUnits: Int = 0,
                assetUUID: UUID? = nil,
                isEncrypted: Bool = false,
                keyID: UUID? = nil,
                language: String? = nil,
                essenceTypeLabel: String = "",
                aspectRaw: String? = nil,
                frameRateRaw: String? = nil,
                channelCount: Int? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.path = path
        self.editRateNum = editRateNum
        self.editRateDen = editRateDen
        self.durationEditUnits = durationEditUnits
        self.assetUUID = assetUUID
        self.isEncrypted = isEncrypted
        self.keyID = keyID
        self.language = language
        self.essenceTypeLabel = essenceTypeLabel
        self.aspectRaw = aspectRaw
        self.frameRateRaw = frameRateRaw
        self.channelCount = channelCount
    }

    /// Edit rate as frames per second.
    public var editRateFPS: Double {
        editRateDen > 0 ? Double(editRateNum) / Double(editRateDen) : 24
    }

    public var durationSeconds: Double {
        durationEditUnits > 0 ? Double(durationEditUnits) / editRateFPS : 0
    }

    /// "H:MM:SS:FF" — the last field is whole edit units (frames), so it is
    /// meaningful for non-integer rates like 24000/1001 as well.
    public var formattedDuration: String {
        let fps = editRateFPS
        let frames = durationEditUnits
        // Integer math for the whole seconds — floating-point truncation can
        // land one second low for rates like 24000/1001.
        let wholeSeconds = editRateNum > 0 ? frames * editRateDen / editRateNum : 0
        let remainderFrames = frames - Int((Double(wholeSeconds) * fps).rounded())
        let h = wholeSeconds / 3600
        let m = (wholeSeconds % 3600) / 60
        let s = wholeSeconds % 60
        let ff = max(0, remainderFrames)
        return String(format: "%d:%02d:%02d:%02d", h, m, s, ff)
    }

    /// Whether the asset can be placed on a reel as essence. A WAV in the
    /// pool is a routing *source*, not reel essence — only a wrapped sound
    /// MXF may land in a reel's sound slot. The WAV's audio reaches a package
    /// through the sound MXF written from the routing at export, never
    /// through `placePoolAsset`.
    public var canPlaceOnReel: Bool {
        if kind == .sound { return path.lowercased().hasSuffix(".mxf") }
        return true
    }

    /// The name the file actually has on disk. Shown alongside `name` once the
    /// two differ, so a rename never hides which file is being referenced.
    public var fileName: String {
        URL(fileURLWithPath: path).lastPathComponent
    }

    /// Whether the operator gave this asset a name of its own.
    public var isRenamed: Bool { !name.isEmpty && name != fileName }

    /// What `editRateNum/editRateDen` counts, so the UI can label it.
    ///
    /// The field holds "units per second" either way, but the unit differs by
    /// source and the two are three orders of magnitude apart. A DCP sound
    /// TRACK FILE is wrapped at the picture's edit rate — 25/1 for a 25 fps
    /// package — while a loose WAV records its sampling rate, 48000/1. The Bin
    /// printed "Hz" for every sound asset, so a correctly-read 25 fps sound
    /// MXF appeared as "25/1 Hz", which reads as a fault rather than a frame
    /// rate.
    public var editRateIsSamplingRate: Bool {
        kind == .sound && !path.lowercased().hasSuffix(".mxf")
    }

    /// A ref ready to drop into a `DCPReel` slot. The ref takes the asset's
    /// MXF-internal UUID when known, so it matches what a CPL would reference.
    ///
    /// The picture geometry travels with it. It did not, and the pool was the
    /// only place that knew: the Bin showed "2048 858 · 24 1" in the asset
    /// row and the inspector, and the ref built from that same asset carried
    /// neither — so a reel whose picture came from the Bin wrote a MainPicture
    /// with no FrameRate and no ScreenAspectRatio. ST 429-7 requires both, and
    /// the package failed validation on a field the app had on screen.
    public func assetRef() -> DCPAssetRef {
        var ref = DCPAssetRef(
            uuid: assetUUID ?? UUID(),
            kind: kind,
            editRateNum: editRateNum, editRateDen: editRateDen,
            intrinsicDuration: durationEditUnits,
            entryPoint: 0, duration: durationEditUnits,
            language: language,
            keyID: isEncrypted ? keyID : nil)
        ref.filePath = path
        if kind == .picture {
            ref.aspectRaw = aspectRaw
            ref.frameRateRaw = frameRateRaw
        }
        return ref
    }

    /// Fills in picture geometry the pool never captured, by probing the file.
    ///
    /// Every asset imported before this was fixed is on disk with `aspectRaw`
    /// and `frameRateRaw` nil, and a saved project carries that gap forward
    /// for ever. Re-importing is not a repair the operator should have to know
    /// about, so the placement path heals the asset instead. Returns nil when
    /// there is nothing to do or nothing to be learnt.
    public func probedPictureGeometry() -> (aspect: String?, frameRate: String?)? {
        guard kind == .picture, aspectRaw == nil || frameRateRaw == nil,
              FileManager.default.fileExists(atPath: path),
              let probe = try? MXFProbe.probe(url: URL(fileURLWithPath: path))
        else { return nil }
        let aspect = aspectRaw ?? probe.aspectRaw
        let frameRate = frameRateRaw ?? probe.frameRateRaw
        guard aspect != aspectRaw || frameRate != frameRateRaw else { return nil }
        return (aspect, frameRate)
    }
}

// MARK: - The pool

public struct DCPAssetPool: Codable, Sendable, Equatable {
    public var assets: [DCPPoolAsset]

    public init(assets: [DCPPoolAsset] = []) {
        self.assets = assets
    }

    public mutating func add(_ asset: DCPPoolAsset) {
        assets.append(asset)
    }

    @discardableResult
    public mutating func remove(id: UUID) -> DCPPoolAsset? {
        guard let index = assets.firstIndex(where: { $0.id == id }) else { return nil }
        return assets.remove(at: index)
    }

    /// Renames a pooled asset. An empty or whitespace-only name resets it to
    /// the file name rather than leaving a blank row.
    public mutating func rename(id: UUID, to newName: String) {
        guard let index = assets.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        assets[index].name = trimmed.isEmpty ? assets[index].fileName : trimmed
    }

    public func asset(id: UUID) -> DCPPoolAsset? {
        assets.first { $0.id == id }
    }

    /// The pooled asset stored at `path`, if it is pooled at all.
    ///
    /// The composition outline knows a reel slot's file path and nothing else
    /// — same position `displayName(forPath:)` is in — so this is what lets a
    /// row down in the CPL tree name the pool entry it stands for. Nil for an
    /// OV-referenced slot, which has no file on this side to describe.
    public func asset(atPath path: String) -> DCPPoolAsset? {
        assets.first { $0.path == path }
    }

    public func assets(ofKind kind: DCPAssetKind) -> [DCPPoolAsset] {
        assets.filter { $0.kind == kind }
    }

    /// What to call the essence at `path` anywhere in the project.
    ///
    /// Reel slots, the composition outline and the audio-routing sheet all
    /// know a path and nothing else, so without this they each printed the
    /// UUID file name while the Bin showed the name the operator had typed.
    /// Falls back to the file name for essence that is not pooled at all
    /// (an OV's assets, resolved by reference).
    public func displayName(forPath path: String) -> String {
        if let asset = assets.first(where: { $0.path == path }), !asset.name.isEmpty {
            return asset.name
        }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    /// Summed in seconds rather than edit units, because pooled assets need
    /// not share an edit rate — adding edit units across rates is meaningless.
    public func totalDurationSeconds(ofKind kind: DCPAssetKind) -> Double {
        assets(ofKind: kind).reduce(0) { $0 + $1.durationSeconds }
    }
}

// MARK: - Import

public enum DCPAssetImporter {

    public enum ImportError: LocalizedError {
        case notFound(String)
        case unsupportedKind(String)
        case unreadableWAV(String)

        public var errorDescription: String? {
            switch self {
            case .notFound(let path):
                return String(localized: "File not found: \(path)")
            case .unsupportedKind(let ext):
                return String(localized: "Unsupported asset type “\(ext)” — expected an MXF, a WAV, or a timed-text XML.")
            case .unreadableWAV(let name):
                return String(localized: "Cannot read “\(name)” as a PCM WAV file.")
            }
        }
    }

    /// Probes a file and turns it into a pool asset. MXFs go through
    /// `MXFProbe`; a plain `.xml` is taken to be a timed-text file, whose
    /// duration cannot be probed — it is recorded as 0 for the caller to
    /// resolve when the asset is placed on a reel. A `.wav` is a sound
    /// *source* for the audio routing: it lands in the bin so the project
    /// tracks it, but it is not reel essence — `canPlaceOnReel` is false for
    /// it and `DCPProjectStore.placePoolAsset` refuses it. Anything else
    /// throws.
    public static func importAsset(at url: URL) throws -> DCPPoolAsset {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ImportError.notFound(url.path)
        }
        switch url.pathExtension.lowercased() {
        case "mxf":
            let probe = try MXFProbe.probe(url: url)
            return DCPPoolAsset(
                name: url.lastPathComponent,
                kind: probe.kind,
                path: url.path,
                editRateNum: probe.editRateNum,
                editRateDen: probe.editRateDen,
                durationEditUnits: probe.durationEditUnits,
                assetUUID: probe.assetUUID,
                isEncrypted: probe.isEncrypted,
                keyID: probe.keyID,
                language: probe.language,
                essenceTypeLabel: probe.essenceTypeLabel,
                // A CPL's MainPicture REQUIRES FrameRate and
                // ScreenAspectRatio. An asset imported from a DCP folder gets
                // them from that package's CPL; a loose MXF has no CPL, and
                // these were left nil — so replacing a reel's picture with one
                // wrote a MainPicture missing both, which is schema-invalid.
                aspectRaw: probe.aspectRaw,
                frameRateRaw: probe.frameRateRaw)
        case "wav":
            guard let probe = DCPWAVProbe.probe(url) else {
                throw ImportError.unreadableWAV(url.lastPathComponent)
            }
            // A WAV has no edit rate of its own; the pool records the sample
            // rate so `durationSeconds` stays sample-accurate and the bin's
            // sound row reads "48000/1 Hz".
            return DCPPoolAsset(
                name: url.lastPathComponent,
                kind: .sound,
                path: url.path,
                editRateNum: probe.sampleRateHz,
                editRateDen: 1,
                durationEditUnits: probe.totalSamples,
                essenceTypeLabel: String(localized: "WAV audio (PCM source)"),
                channelCount: probe.channelCount)
        case "xml":
            return DCPPoolAsset(
                name: url.lastPathComponent,
                kind: .subtitle,
                path: url.path,
                editRateNum: 24, editRateDen: 1,
                durationEditUnits: 0,
                essenceTypeLabel: "Timed Text (XML)")
        default:
            throw ImportError.unsupportedKind(url.pathExtension)
        }
    }

    /// Imports several files. One unreadable file never aborts the batch:
    /// failures are collected with a readable reason and the rest succeed.
    public static func importAssets(at urls: [URL])
        -> (assets: [DCPPoolAsset], failures: [(URL, String)]) {
        var assets: [DCPPoolAsset] = []
        var failures: [(URL, String)] = []
        for url in urls {
            do {
                assets.append(try importAsset(at: url))
            } catch {
                let reason = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
                failures.append((url, reason))
            }
        }
        return (assets, failures)
    }
}
