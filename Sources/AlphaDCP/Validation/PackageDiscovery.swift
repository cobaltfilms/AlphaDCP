import Foundation

// MARK: - Finding the DCPs in a tree
//
// `DCPPackageReader` requires you to already know where the package is: it
// looks for ASSETMAP at exactly the folder you hand it and throws otherwise.
// That is right for "open this DCP" and wrong for QC, where the realistic
// input is a delivery drive with an OV, three VFs and a folder of PDFs on it,
// and the operator wants all of them checked.

public enum PackageKind: String, Sendable, Codable {
    /// Original Version: carries every asset its CPLs reference.
    case ov
    /// Version File: references assets it does not ship, so it needs an OV.
    case vf
    /// Could not be determined — usually because nothing parsed.
    case unknown
}

public struct DiscoveredPackage: Sendable, Identifiable, Equatable {
    /// An XML in the package that could not be loaded at all.
    ///
    /// This category has to exist. Classifying XML by root element means a
    /// file too broken to parse has no root element and therefore falls into
    /// no category — and a validator that let it fall through would report a
    /// package with a shredded CPL as a package with no CPL, or worse, say
    /// nothing. ClairMeta has exactly this hole (`dcp_parse.py` drops
    /// unparseable XML without a word); keeping the casualties is how we
    /// avoid it.
    public struct UnreadableXML: Sendable, Equatable {
        public let url: URL
        public let reason: String
    }

    public var id: URL { rootURL }
    /// The folder holding ASSETMAP.
    public let rootURL: URL
    /// The ASSETMAP itself (`ASSETMAP` or `ASSETMAP.xml`).
    public let assetMapURL: URL
    /// Every XML in the folder whose root element is `PackingList`.
    public let pklURLs: [URL]
    /// Every XML in the folder whose root element is `CompositionPlaylist`.
    public let cplURLs: [URL]
    /// Every XML that could not be read well enough to classify.
    public let unreadableXML: [UnreadableXML]
    /// Determined after parsing; `.unknown` straight out of discovery.
    public var kind: PackageKind

    public var name: String { rootURL.lastPathComponent }

    public init(rootURL: URL, assetMapURL: URL, pklURLs: [URL], cplURLs: [URL],
                unreadableXML: [UnreadableXML] = [],
                kind: PackageKind = .unknown) {
        self.rootURL = rootURL
        self.assetMapURL = assetMapURL
        self.pklURLs = pklURLs
        self.cplURLs = cplURLs
        self.unreadableXML = unreadableXML
        self.kind = kind
    }
}

public enum PackageDiscovery {

    /// The two spellings of the map file, in the order ST 429-9 and InterOp
    /// respectively prefer them.
    static let assetMapNames = ["ASSETMAP", "ASSETMAP.xml"]

    /// The ASSETMAP in this exact folder, if any. Case-insensitive because
    /// packages arrive from case-insensitive volumes with `Assetmap.xml` on
    /// them and refusing those would be pedantry, not validation.
    public static func assetMapURL(in folder: URL) -> URL? {
        let fm = FileManager.default
        for name in assetMapNames {
            let candidate = folder.appendingPathComponent(name)
            if fm.fileExists(atPath: candidate.path) { return candidate }
        }
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return nil }
        for n in names where n.lowercased() == "assetmap" || n.lowercased() == "assetmap.xml" {
            return folder.appendingPathComponent(n)
        }
        return nil
    }

    public static func isPackageRoot(_ folder: URL) -> Bool {
        assetMapURL(in: folder) != nil
    }

    /// Every DCP at or under `url`.
    ///
    /// Depth-limited and symlink-blind on purpose: a QC scan is pointed at a
    /// delivery drive, and neither following a symlink out of the tree nor
    /// descending forty levels into someone's Time Machine backup is ever the
    /// intent. Results are sorted by path so a report is reproducible.
    public static func discover(at url: URL, maxDepth: Int = 6) -> [DiscoveredPackage] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return [] }
        // Pointed at a file inside a package (the ASSETMAP itself, a CPL):
        // treat its folder as the candidate. This is what a drag-and-drop
        // does when the user grabs the wrong thing.
        let start = isDir.boolValue ? url : url.deletingLastPathComponent()

        var found: [DiscoveredPackage] = []
        var seen: Set<String> = []

        func walk(_ folder: URL, depth: Int) {
            let key = folder.standardizedFileURL.path
            guard !seen.contains(key) else { return }
            seen.insert(key)

            if let map = assetMapURL(in: folder) {
                found.append(inventory(root: folder, assetMapURL: map))
                // Do not descend into a package: its contents are assets, and
                // a stray XML in a subfolder is not a second DCP.
                return
            }
            guard depth < maxDepth else { return }
            let contents = (try? fm.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants])) ?? []
            for child in contents {
                let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values?.isSymbolicLink != true, values?.isDirectory == true else { continue }
                walk(child, depth: depth + 1)
            }
        }

        walk(start, depth: 0)
        return found.sorted { $0.rootURL.path < $1.rootURL.path }
    }

    /// Classifies every XML in a package folder by its root element, so the
    /// engine never has to guess from a filename. Real packages name their
    /// CPLs `CPL_<uuid>.xml`, `<uuid>_cpl.xml`, or just `<uuid>.xml` depending
    /// on the tool, and easyDCP accepts all of them.
    static func inventory(root: URL, assetMapURL: URL) -> DiscoveredPackage {
        var pkls: [URL] = []
        var cpls: [URL] = []
        var unreadable: [DiscoveredPackage.UnreadableXML] = []
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        for name in names.sorted() where name.lowercased().hasSuffix(".xml") {
            let url = root.appendingPathComponent(name)
            guard url.path != assetMapURL.path else { continue }
            switch XMLKit.load(url) {
            case .failure(let why):
                unreadable.append(.init(url: url, reason: why.reason))
            case .success(let doc):
                switch doc.rootElement()?.localName {
                case "PackingList": pkls.append(url)
                case "CompositionPlaylist": cpls.append(url)
                default:
                    // An InterOp subtitle document, an OPL, a vendor sidecar.
                    // Legal and none of our business at this stage.
                    break
                }
            }
        }
        return DiscoveredPackage(rootURL: root, assetMapURL: assetMapURL,
                                 pklURLs: pkls, cplURLs: cpls, unreadableXML: unreadable)
    }
}
