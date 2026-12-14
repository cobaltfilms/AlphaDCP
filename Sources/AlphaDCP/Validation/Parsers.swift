import Foundation

// MARK: - Tolerant parsing of the three XML layers
//
// ASSETMAP → PKL → CPL, each parsed into a flat struct that keeps the fields
// the standards constrain, INCLUDING the ones `DCPPackageReader` drops because
// playback does not need them: chunk offsets and volume indices, PKL `Size`
// and `Type`, CPL `IssueDate`, per-asset `AnnotationText`, and whether the
// document carries a `<Signature>` at all.
//
// The parsers are total. Nothing in this file throws or returns nil for the
// document as a whole once the XML is well-formed: a missing element becomes a
// nil field, and it is a rule's job — not the parser's — to decide whether
// that omission is legal. This split is what lets the engine report ten real
// problems with a package instead of stopping at the first one.

// MARK: ASSETMAP

public struct ParsedAssetMap: Sendable {
    public struct Chunk: Sendable, Equatable {
        public var path: String
        public var volumeIndex: Int?
        public var offset: UInt64?
        public var length: UInt64?
    }

    public struct Asset: Sendable {
        public var id: UUID?
        /// The raw `<Id>` text, kept so a rule can complain about a bare UUID
        /// or a malformed URN without the parser having had to reject it.
        public var rawID: String?
        /// ST 429-9 marks the PKL asset with `<PackingList>true</PackingList>`.
        public var isPackingList: Bool
        public var annotationText: String?
        public var chunks: [Chunk]
    }

    public var url: URL
    public var id: UUID?
    public var annotationText: String?
    public var creator: String?
    public var issuer: String?
    public var issueDate: String?
    public var volumeCount: Int?
    public var assets: [Asset]
    /// SMPTE (ST 429-9) vs InterOp, sniffed from the namespace.
    public var isSMPTE: Bool

    /// First chunk path per asset id — the common lookup, and the only one
    /// `DCPPackageReader` ever had.
    public var pathByID: [UUID: String] {
        var out: [UUID: String] = [:]
        for a in assets {
            if let id = a.id, let first = a.chunks.first?.path { out[id] = first }
        }
        return out
    }
}

// MARK: PKL

public struct ParsedPKL: Sendable {
    public struct Asset: Sendable {
        public var id: UUID?
        public var rawID: String?
        public var annotationText: String?
        /// Base64 SHA-1 as written in the PKL.
        public var hash: String?
        public var size: UInt64?
        /// MIME-ish type string, e.g. `application/mxf`, `text/xml`.
        public var type: String?
        /// ST 429-8 optional per-asset original file name (Bv2.1 uses it).
        public var originalFileName: String?
    }

    public var url: URL
    public var id: UUID?
    public var annotationText: String?
    public var issueDate: String?
    public var issuer: String?
    public var creator: String?
    public var groupID: UUID?
    public var assets: [Asset]
    public var isSigned: Bool
    public var isSMPTE: Bool
}

// MARK: CPL

/// What a reel slot is. Kept separate from `DCPAssetKind` (which the authoring
/// model uses) because a validator has to name track types the authoring model
/// cannot produce — closed captions, auxiliary data, stereoscopic picture —
/// and must report them accurately rather than fold them into the nearest
/// thing it knows how to write.
public enum ParsedTrackKind: String, Sendable, CaseIterable {
    case mainPicture = "MainPicture"
    case mainStereoscopicPicture = "MainStereoscopicPicture"
    case mainSound = "MainSound"
    case mainSubtitle = "MainSubtitle"
    case mainCaption = "MainCaption"
    case closedSubtitle = "ClosedSubtitle"
    case closedCaption = "ClosedCaption"
    case mainMarkers = "MainMarkers"
    case auxData = "AuxData"
    case compositionMetadataAsset = "CompositionMetadataAsset"
    case other = "Other"

    var isPicture: Bool { self == .mainPicture || self == .mainStereoscopicPicture }
    var isTimedText: Bool {
        self == .mainSubtitle || self == .mainCaption
            || self == .closedSubtitle || self == .closedCaption
    }
    /// Slots that reference a real track file on disk (as opposed to the
    /// marker track and the metadata asset, which are inline XML).
    var isTrackFile: Bool {
        !(self == .mainMarkers || self == .compositionMetadataAsset || self == .other)
    }
}

public struct ParsedCPL: Sendable {
    public struct TrackAsset: Sendable {
        public var kind: ParsedTrackKind
        public var id: UUID?
        public var rawID: String?
        public var annotationText: String?
        public var editRate: (num: Int, den: Int)?
        public var intrinsicDuration: Int?
        public var entryPoint: Int?
        public var duration: Int?
        public var hash: String?
        public var keyID: UUID?
        public var language: String?
        /// ST 429-7 `FrameRate` (picture only), raw.
        public var frameRateRaw: String?
        public var screenAspectRatio: String?
        /// ST 429-5 `<ResourceID>` on a timed-text slot.
        public var resourceID: UUID?
        /// Marker offsets, for `MainMarkers` slots.
        public var markers: [(label: String, offset: Int)] = []

        /// The slot's on-timeline length: explicit `Duration`, else
        /// IntrinsicDuration − EntryPoint.
        public var effectiveDuration: Int? {
            if let duration { return duration }
            guard let intrinsicDuration else { return nil }
            return max(0, intrinsicDuration - (entryPoint ?? 0))
        }
    }

    public struct Reel: Sendable {
        public var id: UUID?
        public var annotationText: String?
        public var assets: [TrackAsset]

        public func asset(_ kind: ParsedTrackKind) -> TrackAsset? {
            assets.first { $0.kind == kind }
        }
        public var picture: TrackAsset? { assets.first { $0.kind.isPicture } }
        public var sound: TrackAsset? { asset(.mainSound) }
        public var timedText: [TrackAsset] { assets.filter { $0.kind.isTimedText } }
    }

    /// ST 429-16 CompositionMetadataAsset, as far as rules care about it.
    public struct CompositionMetadata: Sendable {
        public var present: Bool = false
        public var id: UUID?
        public var versionNumber: Int?
        public var releaseTerritory: String?
        public var distributor: String?
        public var facility: String?
        public var luminance: String?
        public var mainSoundConfiguration: String?
        public var mainSoundSampleRateHz: Int?
        public var mainPictureStoredArea: (w: Int, h: Int)?
        public var mainPictureActiveArea: (w: Int, h: Int)?
        public var mainPictureActiveAspectRatio: String?
        public var mainSubtitleLanguageList: [String] = []
        /// RDD 52 §8.6.3 ExtensionMetadata triple present and exact.
        public var declaresBv21: Bool = false
        /// Every ExtensionMetadata scope found, for reporting.
        public var extensionScopes: [String] = []
    }

    public var url: URL
    public var id: UUID?
    public var rawID: String?
    public var annotationText: String?
    public var issueDate: String?
    public var issuer: String?
    public var creator: String?
    public var contentTitleText: String?
    public var contentKind: String?
    public var contentVersionID: String?
    public var contentVersionLabel: String?
    public var ratings: [(agency: String, label: String)] = []
    public var reels: [Reel]
    public var metadata: CompositionMetadata
    public var isSigned: Bool
    public var isSMPTE: Bool

    /// The composition's edit rate: the first picture slot's, else the first
    /// slot that has one. A CPL whose reels disagree is a *finding*, not a
    /// parse problem, so the disagreement survives into the rules.
    public var editRate: (num: Int, den: Int)? {
        for reel in reels {
            if let r = reel.picture?.editRate { return r }
        }
        for reel in reels {
            for a in reel.assets where a.editRate != nil { return a.editRate }
        }
        return nil
    }

    /// Every track-file asset in the composition, with its reel index.
    public var trackFileAssets: [(reel: Int, asset: TrackAsset)] {
        reels.enumerated().flatMap { idx, reel in
            reel.assets.filter { $0.kind.isTrackFile }.map { (reel: idx, asset: $0) }
        }
    }
}

// MARK: - The parsers

enum DCPXMLParsers {

    /// Loads and parses an ASSETMAP. Returns a message on failure; the caller
    /// turns it into a finding attributed to the file.
    static func parseAssetMap(_ url: URL) -> Result<ParsedAssetMap, ParseFailure> {
        switch XMLKit.load(url) {
        case .failure(let why): return .failure(why)
        case .success(let doc):
            guard let root = doc.rootElement() else { return .failure(ParseFailure("has no root element")) }
            guard root.localName == "AssetMap" else {
                return .failure(ParseFailure("root element is <\(root.localName ?? "?")>, expected <AssetMap>"))
            }
            var out = ParsedAssetMap(
                url: url,
                id: XMLKit.uuid(root, "Id"),
                annotationText: XMLKit.text(root, "AnnotationText"),
                creator: XMLKit.text(root, "Creator"),
                issuer: XMLKit.text(root, "Issuer"),
                issueDate: XMLKit.text(root, "IssueDate"),
                volumeCount: XMLKit.int(root, "VolumeCount"),
                assets: [],
                isSMPTE: XMLKit.namespaceBlob(root).lowercased().contains("smpte"))

            for assetElem in XMLKit.descendants(of: root, "Asset") {
                var chunks: [ParsedAssetMap.Chunk] = []
                for chunkElem in XMLKit.descendants(of: assetElem, "Chunk") {
                    guard let path = XMLKit.text(chunkElem, "Path") else { continue }
                    chunks.append(ParsedAssetMap.Chunk(path: path,
                                        volumeIndex: XMLKit.int(chunkElem, "VolumeIndex"),
                                        offset: XMLKit.uint64(chunkElem, "Offset"),
                                        length: XMLKit.uint64(chunkElem, "Length")))
                }
                let pklText = XMLKit.text(assetElem, "PackingList")?.lowercased()
                out.assets.append(ParsedAssetMap.Asset(
                    id: XMLKit.uuid(assetElem, "Id"),
                    rawID: XMLKit.text(assetElem, "Id"),
                    // InterOp writes <PackingList/> as an empty flag element;
                    // SMPTE writes <PackingList>true</PackingList>. Both mean
                    // "this is the PKL", so presence-or-true is the test.
                    isPackingList: XMLKit.child(assetElem, "PackingList") != nil
                        && (pklText == nil || pklText == "true" || pklText == "1"),
                    annotationText: XMLKit.text(assetElem, "AnnotationText"),
                    chunks: chunks))
            }
            return .success(out)
        }
    }

    static func parsePKL(_ url: URL) -> Result<ParsedPKL, ParseFailure> {
        switch XMLKit.load(url) {
        case .failure(let why): return .failure(why)
        case .success(let doc):
            guard let root = doc.rootElement() else { return .failure(ParseFailure("has no root element")) }
            guard root.localName == "PackingList" else {
                return .failure(ParseFailure("root element is <\(root.localName ?? "?")>, expected <PackingList>"))
            }
            var out = ParsedPKL(
                url: url,
                id: XMLKit.uuid(root, "Id"),
                annotationText: XMLKit.text(root, "AnnotationText"),
                issueDate: XMLKit.text(root, "IssueDate"),
                issuer: XMLKit.text(root, "Issuer"),
                creator: XMLKit.text(root, "Creator"),
                groupID: XMLKit.uuid(root, "GroupId"),
                assets: [],
                isSigned: !XMLKit.descendants(of: root, "Signature").isEmpty,
                isSMPTE: XMLKit.namespaceBlob(root).lowercased().contains("smpte"))

            for a in XMLKit.descendants(of: root, "Asset") {
                out.assets.append(ParsedPKL.Asset(
                    id: XMLKit.uuid(a, "Id"),
                    rawID: XMLKit.text(a, "Id"),
                    annotationText: XMLKit.text(a, "AnnotationText"),
                    hash: XMLKit.text(a, "Hash"),
                    size: XMLKit.uint64(a, "Size"),
                    type: XMLKit.text(a, "Type"),
                    originalFileName: XMLKit.text(a, "OriginalFileName")))
            }
            return .success(out)
        }
    }

    static func parseCPL(_ url: URL) -> Result<ParsedCPL, ParseFailure> {
        switch XMLKit.load(url) {
        case .failure(let why): return .failure(why)
        case .success(let doc):
            guard let root = doc.rootElement() else { return .failure(ParseFailure("has no root element")) }
            guard root.localName == "CompositionPlaylist" else {
                return .failure(ParseFailure("root element is <\(root.localName ?? "?")>, expected <CompositionPlaylist>"))
            }
            let smpte = XMLKit.namespaceBlob(root).lowercased().contains("smpte")
            var out = ParsedCPL(
                url: url,
                id: XMLKit.uuid(root, "Id"),
                rawID: XMLKit.text(root, "Id"),
                annotationText: XMLKit.text(root, "AnnotationText"),
                issueDate: XMLKit.text(root, "IssueDate"),
                issuer: XMLKit.text(root, "Issuer"),
                creator: XMLKit.text(root, "Creator"),
                contentTitleText: XMLKit.text(root, "ContentTitleText"),
                contentKind: XMLKit.text(root, "ContentKind"),
                reels: [],
                metadata: .init(),
                isSigned: !XMLKit.descendants(of: root, "Signature").isEmpty,
                isSMPTE: smpte)

            if let cv = XMLKit.child(root, "ContentVersion") {
                out.contentVersionID = XMLKit.text(cv, "Id")
                out.contentVersionLabel = XMLKit.text(cv, "LabelText")
            }
            if let list = XMLKit.child(root, "RatingList") {
                for r in XMLKit.children(list, "Rating") {
                    out.ratings.append((agency: XMLKit.text(r, "Agency") ?? "",
                                        label: XMLKit.text(r, "Label") ?? ""))
                }
            }

            for reelElem in XMLKit.descendants(of: root, "Reel") {
                var reel = ParsedCPL.Reel(id: XMLKit.uuid(reelElem, "Id"),
                                          annotationText: XMLKit.text(reelElem, "AnnotationText"),
                                          assets: [])
                // AssetList children are the track slots. Iterating the
                // AssetList's children (rather than looking up known names)
                // means an unknown slot type is *reported* rather than
                // invisible — a CPL carrying a track we do not understand is
                // exactly the thing a validator must not stay silent about.
                let assetList = XMLKit.child(reelElem, "AssetList") ?? reelElem
                for child in (assetList.children ?? []).compactMap({ $0 as? XMLElement }) {
                    reel.assets.append(parseTrackAsset(child))
                }
                out.reels.append(reel)
            }

            out.metadata = parseCompositionMetadata(root)
            return .success(out)
        }
    }

    private static func parseTrackAsset(_ e: XMLElement) -> ParsedCPL.TrackAsset {
        let kind = ParsedTrackKind(rawValue: e.localName ?? "") ?? .other
        var a = ParsedCPL.TrackAsset(
            kind: kind,
            id: XMLKit.uuid(e, "Id"),
            rawID: XMLKit.text(e, "Id"),
            annotationText: XMLKit.text(e, "AnnotationText"),
            editRate: XMLKit.rate(XMLKit.text(e, "EditRate")),
            intrinsicDuration: XMLKit.int(e, "IntrinsicDuration"),
            entryPoint: XMLKit.int(e, "EntryPoint"),
            duration: XMLKit.int(e, "Duration"),
            hash: XMLKit.text(e, "Hash"),
            keyID: XMLKit.uuid(e, "KeyId"),
            language: XMLKit.text(e, "Language"),
            frameRateRaw: XMLKit.text(e, "FrameRate"),
            screenAspectRatio: XMLKit.text(e, "ScreenAspectRatio"),
            resourceID: XMLKit.uuid(e, "ResourceId"))

        if kind == .mainMarkers {
            for m in XMLKit.descendants(of: e, "Marker") {
                guard let label = XMLKit.text(m, "Label"),
                      let offset = XMLKit.int(m, "Offset") else { continue }
                a.markers.append((label: label, offset: offset))
            }
        }
        return a
    }

    static func parseCompositionMetadata(_ root: XMLElement) -> ParsedCPL.CompositionMetadata {
        var meta = ParsedCPL.CompositionMetadata()
        guard let asset = XMLKit.descendants(of: root, "CompositionMetadataAsset").first else {
            return meta
        }
        meta.present = true
        meta.id = XMLKit.uuid(asset, "Id")
        meta.versionNumber = XMLKit.int(asset, "VersionNumber")
        meta.releaseTerritory = XMLKit.text(asset, "ReleaseTerritory")
        meta.distributor = XMLKit.text(asset, "Distributor")
        meta.facility = XMLKit.text(asset, "Facility")
        meta.luminance = XMLKit.text(asset, "Luminance")
        meta.mainSoundConfiguration = XMLKit.text(asset, "MainSoundConfiguration")
        if let rate = XMLKit.text(asset, "MainSoundSampleRate") {
            meta.mainSoundSampleRateHz = rate.split(separator: " ").first.flatMap { Int($0) }
        }
        if let s = XMLKit.child(asset, "MainPictureStoredArea"),
           let w = XMLKit.int(s, "Width"), let h = XMLKit.int(s, "Height") {
            meta.mainPictureStoredArea = (w, h)
        }
        if let s = XMLKit.child(asset, "MainPictureActiveArea"),
           let w = XMLKit.int(s, "Width"), let h = XMLKit.int(s, "Height") {
            meta.mainPictureActiveArea = (w, h)
        }
        meta.mainPictureActiveAspectRatio = XMLKit.text(asset, "MainPictureActiveAspectRatio")
        if let langs = XMLKit.text(asset, "MainSubtitleLanguageList") {
            meta.mainSubtitleLanguageList = langs.split { $0 == " " || $0 == "," }.map(String.init)
        }

        for ext in XMLKit.descendants(of: asset, "ExtensionMetadata") {
            if let scope = ext.attribute(forName: "scope")?.stringValue {
                meta.extensionScopes.append(scope)
            }
            // RDD 52 §8.6.3 — the Bv2.1 declaration is this exact triple and
            // nothing else. Matching loosely here would make the whole RDD 52
            // rule family fire on packages that never claimed the profile.
            guard ext.attribute(forName: "scope")?.stringValue == "http://isdcf.com/ns/cplmd/app",
                  XMLKit.text(ext, "Name") == "Application" else { continue }
            for prop in XMLKit.descendants(of: ext, "Property") {
                if XMLKit.text(prop, "Name") == "DCP Constraints Profile",
                   XMLKit.text(prop, "Value") == "SMPTE-RDD-52:2020-Bv2.1" {
                    meta.declaresBv21 = true
                }
            }
        }
        return meta
    }
}
