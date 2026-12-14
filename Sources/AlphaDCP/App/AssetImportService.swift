import AppKit
import UniformTypeIdentifiers
import AlphaSubCore
import AlphaSubDCPRead
import AlphaDCPKit

// MARK: - Asset import service
//
// The UI-facing half of asset import, kept out of `AlphaDCPModel` so the
// panels, the loose-file classification, and the DCP→pool bridging live in
// one tested-in-isolation place. Everything here is static and side-effect
// free apart from presenting an `NSOpenPanel`: the service returns VALUES,
// the host mutates the store. The store discipline the host must follow is:
//
//     model.markDirty()
//     store.snapshotForUndo()
//     for asset in assets { store.addPoolAsset(asset) }   // dedupes by path
//
// Panel functions return the chosen URLs (empty on cancel); importing them
// stays with the host (`DCPAssetImporter.importAssets(at:)` for pool media,
// the subtitle-source path for timed text), so failure reporting keeps a
// single owner.
//
// Requires `registerAllFormats()` to have run (the app does it at launch) —
// the subtitle panel and the loose-file fallback both ask `FormatRegistry`
// which extensions it can read.

public enum AssetImportService {

    // MARK: Kind-specific open panels

    /// Picture sources: picture MXFs plus the unwrap/encode inputs a lab
    /// hands over (J2K codestreams, DPX/TIFF sequences, QuickTime wrappers).
    public static func openVideoPanel() -> [URL] {
        runPanel(message: String(localized: "Choose video files (picture MXF, J2K, DPX/TIFF, QuickTime) to add to the asset pool."),
                 extensions: videoExtensions)
    }

    /// Sound sources: sound MXFs and broadcast WAV/AIFF.
    public static func openAudioPanel() -> [URL] {
        runPanel(message: String(localized: "Choose audio files (sound MXF, WAV, AIFF) to add to the asset pool."),
                 extensions: audioExtensions)
    }

    /// Timed text: DCP subtitle XML (InterOp CineCanvas / SMPTE 428-7),
    /// subtitle MXFs (429-5), and everything `FormatRegistry` can import
    /// (SRT, TTML, WebVTT, STL…).
    public static func openSubtitlePanel() -> [URL] {
        runPanel(message: String(localized: "Choose subtitle files to add to this project."),
                 extensions: subtitleExtensions)
    }

    /// The original catch-all: anything any of the kind-specific panels
    /// would accept.
    public static func openAssetPanel() -> [URL] {
        runPanel(message: String(localized: "Choose media files to add to the asset pool."),
                 extensions: videoExtensions + audioExtensions + subtitleExtensions)
    }

    // MARK: Extension sets

    public static let videoExtensions = ["mxf", "j2c", "j2k", "dpx", "tif", "tiff", "mov", "mp4", "mkv"]
    public static let audioExtensions = ["mxf", "wav", "aif", "aiff"]

    /// `.xml` and `.mxf` plus every extension a registered subtitle importer
    /// advertises, deduplicated, lowercased, sorted for determinism.
    public static var subtitleExtensions: [String] {
        var exts: Set<String> = ["xml", "mxf"]
        for importer in FormatRegistry.shared.allImporters {
            exts.formUnion(importer.fileExtensions.map { $0.lowercased() })
        }
        return exts.sorted()
    }

    // MARK: Folders

    /// A dropped or picked folder contributes every importable file inside
    /// it. Only MXF and timed-text XML are collected from folders: a folder
    /// of camera media full of XML sidecars and stills should not turn each
    /// one into a reported failure — the importer's per-file failure list is
    /// for files the user explicitly aimed at.
    public static func expandedToImportableFiles(_ url: URL) -> [URL] {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return [url] }
        guard let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: nil) else { return [] }
        var urls: [URL] = []
        for case let fileURL as URL in enumerator {
            let ext = fileURL.pathExtension.lowercased()
            guard ext == "mxf" || ext == "xml" else { continue }
            // Pointing at a DCP to collect its MXFs also walks past the CPL,
            // PKL, ASSETMAP and VOLINDEX. Those describe the package; they are
            // not assets in it, and taking each for timed text filled the bin
            // with subtitle rows to be deleted one by one.
            if ext == "xml", isPackagingXML(at: fileURL) { continue }
            urls.append(fileURL)
        }
        return urls.sorted { $0.path < $1.path }
    }

    /// True when `url` is a folder holding an ASSETMAP — a DCP.
    public static func isDCPFolder(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return false }
        return ["ASSETMAP.xml", "ASSETMAP"].contains {
            FileManager.default.fileExists(atPath: url.appendingPathComponent($0).path)
        }
    }

    /// A subtitle in a text format — SRT, WebVTT, STL, TTML… — as opposed to
    /// DCP essence. These are parsed into an editable subtitle source; an MXF
    /// or a DCP subtitle XML goes into the Assets as the file it is.
    public static func isSubtitleTextFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty, !["mxf", "xml", "wav", "aif", "aiff"].contains(ext),
              !isVideoContainer(url) else { return false }
        return FormatRegistry.shared.importer(forFileExtension: ext) != nil
    }

    /// A DCP subtitle XML as it sits in a package: CineCanvas `DCSubtitle` or
    /// ST 428-7 `SubtitleReel`, by its root element. The packaging XMLs (CPL,
    /// PKL, ASSETMAP, VOLINDEX) are not. (A subtitle MXF is recognised once
    /// probed, in `importFiles`, rather than probed twice.)
    public static func isDCPSubtitleXML(_ url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "xml",
              let root = xmlRootElement(at: url) else { return false }
        return ["dcsubtitle", "subtitlereel"].contains(root)
    }

    // MARK: DCP import → asset pool

    /// Turns every asset an imported DCP references into pool assets, so a
    /// package the user just opened is browsable in the Bin instead of
    /// leaving it empty.
    ///
    /// Walks every composition's reels — multi-CPL packages reference
    /// different subtitle assets per CPL while sharing picture/sound — and
    /// deduplicates by absolute path: a 6-reel package references the same
    /// MXF from every reel in reference mode, and `DCPProjectStore` dedupes
    /// by path too, but there is no point handing it six obvious copies.
    ///
    /// Refs without a `filePath` are skipped: OV-referenced essence lives in
    /// another package, and project-authored subtitle slots (the multi-reel
    /// reader re-points `reel.subtitle` at an imported track) have no file
    /// to pool — their essence is already a subtitle source.
    public static func poolAssets(from result: DCPPackageReader.ImportResult,
                                  packageURL: URL) -> [DCPPoolAsset] {
        let compositions = result.compositions.isEmpty ? [result.composition] : result.compositions
        return poolAssets(fromCompositions: compositions)
    }

    /// The compositions-only core of `poolAssets(from:packageURL:)`, split out
    /// so the dedupe/skip logic is unit-testable: `ImportResult` has no public
    /// memberwise init (it lives in AlphaSubDCPRead), while `DCPComposition`
    /// does. Behaviour is identical — the public entry point just flattens the
    /// result's compositions first.
    static func poolAssets(fromCompositions compositions: [DCPComposition]) -> [DCPPoolAsset] {
        var seenPaths: Set<String> = []
        var assets: [DCPPoolAsset] = []
        for composition in compositions {
            for reel in composition.reels {
                for ref in [reel.picture, reel.sound, reel.subtitle] {
                    guard let ref, let path = ref.filePath, !path.isEmpty else { continue }
                    guard seenPaths.insert(path).inserted else { continue }
                    assets.append(DCPPoolAsset(
                        name: URL(fileURLWithPath: path).lastPathComponent,
                        kind: ref.kind,
                        path: path,
                        editRateNum: ref.editRateNum,
                        editRateDen: ref.editRateDen,
                        durationEditUnits: ref.intrinsicDuration,
                        assetUUID: ref.uuid,
                        isEncrypted: ref.keyID != nil,
                        keyID: ref.keyID,
                        language: ref.language,
                        essenceTypeLabel: essenceLabel(for: ref),
                        // Carried from the CPL rather than probed: the package
                        // already states the aspect and frame rate, and
                        // MXFProbe does not read them out of the essence.
                        aspectRaw: ref.aspectRaw,
                        frameRateRaw: ref.frameRateRaw))
                }
            }
        }
        return assets
    }

    /// A best-effort essence label for an imported ref — we did not probe the
    /// file, so this says what the CPL claims, not what the bytes contain.
    ///
    /// English on purpose: the label is saved in the project, so it is
    /// translated where it is drawn (`localizedEssenceTypeLabel`) and a
    /// project opened in another language reads in that language.
    private static func essenceLabel(for ref: DCPAssetRef) -> String {
        let isMXF = ref.filePath?.lowercased().hasSuffix(".mxf") ?? false
        switch ref.kind {
        case .picture:  return isMXF ? "MXF picture track" : "Picture"
        case .sound:    return isMXF ? "MXF sound track" : "Sound"
        case .subtitle: return isMXF ? "Timed Text (MXF)" : "Timed Text (XML)"
        }
    }

    // MARK: XML sniffing

    /// Root element names of the XML documents that make up a DCP's
    /// *packaging* rather than any of its content.
    public static let packagingXMLRoots: Set<String> = [
        "compositionplaylist", "packinglist", "assetmap", "volumeindex"
    ]

    /// True when the file at `url` is one of a DCP's packaging documents.
    ///
    /// Decided by the root element, not the filename: a CPL is routinely
    /// renamed, and the ISDCF conventions that would let a name be read are
    /// not binding on anyone.
    public static func isPackagingXML(at url: URL) -> Bool {
        guard let root = xmlRootElement(at: url) else { return false }
        return packagingXMLRoots.contains(root)
    }

    /// The local name of an XML file's root element, lowercased — `nil` when
    /// the file does not parse as XML at all.
    ///
    /// A denylist of packaging roots rather than an allowlist of subtitle
    /// roots, so an XML timed-text flavour nobody here anticipated still
    /// reaches the importer that can speak for it.
    public static func xmlRootElement(at url: URL) -> String? {
        guard let parser = XMLParser(contentsOf: url) else { return nil }
        // Namespace processing on, so `elementName` arrives as the local name:
        // SMPTE subtitle reels and CPLs are both routinely prefixed.
        parser.shouldProcessNamespaces = true
        let sniffer = RootElementSniffer()
        parser.delegate = sniffer
        parser.parse()
        return sniffer.root?.lowercased()
    }

    /// Reads the first element and stops. The rest of the document may be
    /// megabytes of subtitle text, and none of it changes the answer.
    private final class RootElementSniffer: NSObject, XMLParserDelegate {
        var root: String?
        func parser(_ parser: XMLParser, didStartElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?,
                    attributes attributeDict: [String: String] = [:]) {
            root = elementName
            parser.abortParsing()
        }
    }

    // MARK: Loose-file classification

    /// Decides picture vs sound vs subtitle for a loose file.
    ///
    /// MXFs go through `MXFProbe` — the extension says nothing about the
    /// essence inside. `.xml` is taken to be timed text (a CPL or PKL dropped
    /// here is a user error the import will surface, not something to guess
    /// around). WAV/AIFF are sound; the image wrappers are picture; an
    /// extension `FormatRegistry` can read is a subtitle. Anything else is
    /// genuinely unknown, and `nil` is the honest answer.
    public static func kind(forFileAt url: URL) -> DCPAssetKind? {
        switch url.pathExtension.lowercased() {
        case "mxf":
            return (try? MXFProbe.probe(url: url))?.kind
        case "xml":
            // A package describing itself is not content. Importing a folder
            // walks a whole DCP, where the CPL, PKL, ASSETMAP and VOLINDEX
            // outnumber the subtitle assets — calling each one timed text put
            // several bogus subtitle rows in the bin for every real one, to be
            // removed by hand.
            return isPackagingXML(at: url) ? nil : .subtitle
        case "wav", "aif", "aiff":
            return .sound
        case "j2c", "j2k", "dpx", "tif", "tiff", "mov", "mp4", "mkv":
            return .picture
        default:
            if FormatRegistry.shared.importer(forFileExtension: url.pathExtension) != nil {
                return .subtitle
            }
            return nil
        }
    }

    /// A video container — the input Create Picture from Video encodes, as
    /// opposed to the MXF essence the bin takes as it is.
    /// A container, or an MXF master (OP1a: a PAD, an Avid or Resolve
    /// export) — see `MXFMaster`. DCP essence MXFs are not.
    public static func isVideoContainer(_ url: URL) -> Bool {
        ["mov", "mp4", "mkv"].contains(url.pathExtension.lowercased()) || MXFMaster.isMaster(url)
    }

    /// Why Import Video… will not put this file in the bin. The video panel
    /// offers frame sequences alongside MXFs and video containers; a container
    /// goes to Create Picture from Video, a loose frame goes nowhere yet, and
    /// the message names what the file is rather than claiming it could not
    /// be read.
    public static func pictureImportBlocker(for url: URL) -> String {
        let name = url.lastPathComponent
        switch url.pathExtension.lowercased() {
        case "j2c", "j2k", "dpx", "tif", "tiff":
            return String(localized: "“\(name)” is a single picture frame. This version imports picture only as a JPEG 2000 MXF — wrap the sequence into a track file first.")
        default:
            return String(localized: "“\(name)” is not DCP picture essence — expected a JPEG 2000 picture MXF.")
        }
    }

    // MARK: Panel plumbing

    /// Runs a files-only, multi-select open panel restricted to the given
    /// extensions. Uses `UTType` when every extension resolves to one,
    /// falling back to the deprecated-but-functional `allowedFileTypes` for
    /// extensions the system type tree doesn't know (`.j2c`, `.dpx`…).
    private static func runPanel(message: String, extensions: [String]) -> [URL] {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.prompt = String(localized: "Import")
        panel.message = message
        let types = extensions.compactMap { UTType(filenameExtension: $0) }
        if types.count == extensions.count, !types.isEmpty {
            panel.allowedContentTypes = types
        } else {
            panel.allowedFileTypes = extensions
        }
        guard panel.runModal() == .OK else { return [] }
        return panel.urls
    }
}
