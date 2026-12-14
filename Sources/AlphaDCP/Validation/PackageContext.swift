import Foundation
import AlphaSubDCPRead

// MARK: - Everything the rules see
//
// One pass over the package produces this; every rule then reads it. The
// parse-stage findings live here too, so a rule never has to distinguish
// "absent" from "unparseable" — if the CPL failed to load, `cpls` is empty and
// the reason is already in `parseFindings`.
//
// Building this never throws. There is no such thing as a package too broken
// to describe: at worst the context holds nothing but a finding saying the
// ASSETMAP is not XML, and the report says exactly that.

public struct PackageContext: Sendable {

    /// A file on disk as the filesystem sees it, keyed by path relative to the
    /// package root — which is the form ASSETMAP and PKL both reference.
    public struct FileFacts: Sendable, Equatable {
        public var relativePath: String
        public var url: URL
        public var size: UInt64
        public init(relativePath: String, url: URL, size: UInt64) {
            self.relativePath = relativePath
            self.url = url
            self.size = size
        }
    }

    /// Facts lifted out of a timed-text track file itself. The CPL/PKL/ASSETMAP
    /// IssueDates are visible in the package's XML; the subtitle document's own
    /// IssueDate is not — it lives inside the 429-5 MXF (or, in InterOp, in a
    /// standalone XML file) and has to be read out of the essence.
    public struct TimedTextFact: Sendable, Equatable {
        /// The CPL asset id of the timed-text track file.
        public var assetID: UUID?
        /// Path relative to the package root, as the ASSETMAP gave it.
        public var relativePath: String
        /// The IssueDate exactly as written inside the wrapped XML; nil when
        /// the document carries none.
        public var issueDate: String?
        public init(assetID: UUID?, relativePath: String, issueDate: String?) {
            self.assetID = assetID
            self.relativePath = relativePath
            self.issueDate = issueDate
        }
    }

    /// Facts lifted out of a sound track file's descriptor.
    ///
    /// The channel count and the ST 429-2 channel assignment are stated
    /// nowhere in the package's XML — the CPL's `MainSoundConfiguration`
    /// *claims* a layout, and only the MXF can confirm it. Both mismatches
    /// have shipped: a CPL declaring 5.1 over an eight-channel 7.1 mix, and a
    /// sound file declaring no assignment at all.
    public struct SoundFact: Sendable, Equatable {
        public var assetID: UUID?
        public var relativePath: String
        public var channelCount: Int
        /// The ST 429-2 Annex A configuration number, or nil when the file
        /// declares none ("Not Labeled" — which is not a legal DCP value).
        public var channelAssignment: Int?
        public var sampleRateHz: Int
        /// True when the essence is immersive audio (Dolby Atmos), which is a
        /// sound asset but not a PCM sound track file.
        public var isImmersive: Bool

        public init(assetID: UUID?, relativePath: String, channelCount: Int,
                    channelAssignment: Int?, sampleRateHz: Int,
                    isImmersive: Bool = false) {
            self.assetID = assetID
            self.relativePath = relativePath
            self.channelCount = channelCount
            self.channelAssignment = channelAssignment
            self.sampleRateHz = sampleRateHz
            self.isImmersive = isImmersive
        }
    }

    public var package: DiscoveredPackage
    public var assetMap: ParsedAssetMap?
    public var pkls: [ParsedPKL]
    public var cpls: [ParsedCPL]
    /// Everything actually present in the package folder, recursively.
    public var inventory: [String: FileFacts]
    /// One entry per timed-text track file the package ships and we could
    /// read. VFs contribute nothing (their essence lives in the OV) and
    /// encrypted tracks neither — a rule cannot judge what it could not read.
    public var timedTextFacts: [TimedTextFact]
    /// Whether each timed-text track file's own font can draw its own text.
    /// One entry per shipped track file, unreadable ones included — see
    /// `TimedTextFontFact.Status`. Empty when `options.inspectTimedTextEssence`
    /// is off.
    public var timedTextFontFacts: [TimedTextFontFact] = []
    /// Sound descriptors, one per distinct sound track file. Empty when
    /// `options.inspectSoundEssence` is off.
    public var soundFacts: [SoundFact] = []
    /// JPEG 2000 codestream scan, one entry per distinct picture track file.
    /// Empty when `options.j2kScan` is `.none`.
    public var pictureFacts: [PictureFact] = []
    /// The MXF header of each picture track file. Empty when
    /// `options.inspectPictureDescriptor` is off.
    public var pictureDescriptorFacts: [PictureDescriptorFact] = []
    /// The XML signature of every CPL and PKL, verified. Unsigned documents
    /// are present too, so a rule can require a signature.
    public var signatureFacts: [SignatureFact] = []
    /// Findings produced while parsing — malformed XML, wrong root element,
    /// a missing ASSETMAP. Emitted by the context builder, not by any rule.
    public var parseFindings: [Finding]
    /// How thorough this run is. Lives on the context rather than being passed
    /// to `check` so that a rule's signature stays a pure function of what it
    /// is looking at.
    public var options: ValidationOptions

    public init(package: DiscoveredPackage,
                assetMap: ParsedAssetMap? = nil,
                pkls: [ParsedPKL] = [],
                cpls: [ParsedCPL] = [],
                inventory: [String: FileFacts] = [:],
                timedTextFacts: [TimedTextFact] = [],
                parseFindings: [Finding] = [],
                options: ValidationOptions = ValidationOptions()) {
        self.package = package
        self.assetMap = assetMap
        self.pkls = pkls
        self.cpls = cpls
        self.inventory = inventory
        self.timedTextFacts = timedTextFacts
        self.parseFindings = parseFindings
        self.options = options
    }

    // MARK: Convenience the rules lean on

    public var rootURL: URL { package.rootURL }

    /// Union of every PKL asset, keyed by id. Multi-PKL packages are legal;
    /// duplicate ids across PKLs are a finding, and the first wins here so the
    /// rule that reports the duplicate is the only one that sees it.
    public var pklAssetsByID: [UUID: ParsedPKL.Asset] {
        var out: [UUID: ParsedPKL.Asset] = [:]
        for pkl in pkls {
            for a in pkl.assets {
                guard let id = a.id else { continue }
                if out[id] == nil { out[id] = a }
            }
        }
        return out
    }

    /// Asset id → its path relative to the package root, from the ASSETMAP.
    public var assetPathsByID: [UUID: String] { assetMap?.pathByID ?? [:] }

    /// Every asset id any CPL references in a track-file slot.
    public var referencedTrackFileIDs: Set<UUID> {
        var out: Set<UUID> = []
        for cpl in cpls {
            for (_, asset) in cpl.trackFileAssets {
                if let id = asset.id { out.insert(id) }
            }
        }
        return out
    }

    /// The file for an asset id, if the ASSETMAP places it and it exists.
    public func file(for id: UUID) -> FileFacts? {
        guard let rel = assetPathsByID[id] else { return nil }
        return inventory[normalize(rel)]
    }

    /// ASSETMAP and PKL both write paths with forward slashes and sometimes a
    /// leading `./`. Normalising once here means every lookup agrees.
    public func normalize(_ path: String) -> String {
        var p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while p.hasPrefix("./") { p.removeFirst(2) }
        while p.hasPrefix("/") { p.removeFirst() }
        return p
    }

    /// True when the package declares the Bv2.1 constraints profile on any
    /// CPL. RDD 52 rules are gated on this: measuring a plain SMPTE 429 or an
    /// InterOp package against a profile it never claimed fills the report
    /// with violations of a spec the package was never built to.
    public var declaresBv21: Bool {
        cpls.contains { $0.metadata.declaresBv21 }
    }

    public var isSMPTE: Bool {
        if let first = cpls.first { return first.isSMPTE }
        return assetMap?.isSMPTE ?? false
    }
}

// MARK: - Building it

public enum PackageContextBuilder {

    /// Parses a discovered package into a context. Total: every failure
    /// becomes a finding.
    public static func build(_ package: DiscoveredPackage,
                             options: ValidationOptions = ValidationOptions()) -> PackageContext {
        var findings: [Finding] = []
        var ctx = PackageContext(package: package, options: options)

        ctx.inventory = takeInventory(root: package.rootURL)

        switch DCPXMLParsers.parseAssetMap(package.assetMapURL) {
        case .success(let map):
            ctx.assetMap = map
        case .failure(let why):
            findings.append(Finding(
                ruleID: "PARSE-ASSETMAP",
                clause: "SMPTE ST 429-9",
                severity: .error,
                message: "The ASSETMAP \(why.reason).",
                assetPath: package.assetMapURL.lastPathComponent))
        }

        // XML the discovery pass could not classify because it could not read
        // it. Reported before anything else: an operator whose CPL is shredded
        // needs that sentence, not a downstream rule complaining that the
        // package has no composition.
        for broken in package.unreadableXML {
            findings.append(Finding(
                ruleID: "PARSE-XML",
                clause: "SMPTE ST 429-2 §6",
                severity: .error,
                message: "\(broken.url.lastPathComponent) \(broken.reason).",
                detail: "The file is in the package but cannot be read, so nothing it declares could be checked.",
                assetPath: broken.url.lastPathComponent))
        }

        for url in package.pklURLs {
            switch DCPXMLParsers.parsePKL(url) {
            case .success(let pkl): ctx.pkls.append(pkl)
            case .failure(let why):
                findings.append(Finding(
                    ruleID: "PARSE-PKL",
                    clause: "SMPTE ST 429-8",
                    severity: .error,
                    message: "The packing list \(url.lastPathComponent) \(why.reason).",
                    assetPath: url.lastPathComponent))
            }
        }

        for url in package.cplURLs {
            switch DCPXMLParsers.parseCPL(url) {
            case .success(let cpl): ctx.cpls.append(cpl)
            case .failure(let why):
                findings.append(Finding(
                    ruleID: "PARSE-CPL",
                    clause: "SMPTE ST 429-7",
                    severity: .error,
                    message: "The composition playlist \(url.lastPathComponent) \(why.reason).",
                    assetPath: url.lastPathComponent))
            }
        }

        // Subtitled-first, then by title, so multi-CPL packages report in the
        // same order the reel editor shows them.
        ctx.cpls.sort { a, b in
            let aSubs = a.reels.contains { !$0.timedText.isEmpty }
            let bSubs = b.reels.contains { !$0.timedText.isEmpty }
            if aSubs != bSubs { return aSubs }
            return (a.contentTitleText ?? "") < (b.contentTitleText ?? "")
        }

        if options.inspectTimedTextEssence {
            let timedText = extractTimedText(ctx)
            ctx.timedTextFacts = timedText.issueDates
            ctx.timedTextFontFacts = timedText.fonts
        }

        if options.inspectSoundEssence {
            ctx.soundFacts = extractSoundFacts(ctx)
        }

        // XML only, and a server checks all of it before ingest: always on.
        ctx.signatureFacts = extractSignatureFacts(ctx)

        if options.inspectPictureDescriptor {
            ctx.pictureDescriptorFacts = extractPictureDescriptorFacts(ctx)
        }

        if options.j2kScan != .none {
            ctx.pictureFacts = PictureEssenceScanner.scan(ctx, depth: options.j2kScan)
        }

        ctx.package.kind = classify(ctx)
        ctx.parseFindings = findings
        return ctx
    }

    /// Discovery + parse in one call, for the common "QC this folder" path.
    public static func build(at url: URL,
                             options: ValidationOptions = ValidationOptions()) -> [PackageContext] {
        PackageDiscovery.discover(at: url).map { build($0, options: options) }
    }

    /// OV or VF, decided structurally.
    ///
    /// A VF is a package whose CPLs reference track files it does not ship —
    /// that is the definition, and it is checkable. The ISDCF name is only
    /// consulted when nothing parsed, because names lie: re-wrapping an OV
    /// through a tool that keeps the folder name produces a package called
    /// `…_OV` that is structurally a VF, and the structure is what a server
    /// will act on.
    static func classify(_ ctx: PackageContext) -> PackageKind {
        guard ctx.assetMap != nil, !ctx.cpls.isEmpty else {
            let name = ctx.package.name.uppercased()
            if name.contains("_VF") { return .vf }
            if name.contains("_OV") { return .ov }
            return .unknown
        }
        let shipped = Set(ctx.assetMap?.pathByID.keys ?? [:].keys)
        let referenced = ctx.referencedTrackFileIDs
        return referenced.isSubset(of: shipped) ? .ov : .vf
    }

    /// Every file under the package root, keyed by relative path.
    ///
    /// Sizes come from the directory enumerator's cached resource values, so
    /// this is one stat per file and not one per lookup — it runs on packages
    /// with thousands of assets.
    static func takeInventory(root: URL) -> [String: PackageContext.FileFacts] {
        var out: [String: PackageContext.FileFacts] = [:]
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: keys,
                                    options: [.skipsHiddenFiles]) else { return out }
        let prefix = root.standardizedFileURL.path.hasSuffix("/")
            ? root.standardizedFileURL.path
            : root.standardizedFileURL.path + "/"
        for case let url as URL in e {
            guard let v = try? url.resourceValues(forKeys: Set(keys)),
                  v.isRegularFile == true, v.isSymbolicLink != true else { continue }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(prefix) else { continue }
            let rel = String(path.dropFirst(prefix.count))
            out[rel] = .init(relativePath: rel, url: url, size: UInt64(v.fileSize ?? 0))
        }
        return out
    }

    // MARK: Timed-text essence

    // The IssueDate extractor that used to live here reads the same bytes as
    // the font-coverage pass, so both facts now come out of one read — see
    // `extractTimedText` in TimedTextFonts.swift.

    // MARK: Sound essence

    /// Reads the descriptor of every sound track file the package ships.
    ///
    /// Only the MXF header is touched — a 5 GB sound file costs the same as a
    /// 5 MB one. Unreadable files (encrypted, or referenced by a VF and not
    /// shipped) produce no fact: a rule cannot judge what it could not read,
    /// and a missing VF asset is reported elsewhere.
    static func extractSoundFacts(_ ctx: PackageContext) -> [PackageContext.SoundFact] {
        var seen: Set<UUID> = []
        var out: [PackageContext.SoundFact] = []
        for cpl in ctx.cpls {
            for (_, asset) in cpl.trackFileAssets
            where asset.kind == .mainSound || asset.kind == .auxData {
                guard let id = asset.id, seen.insert(id).inserted,
                      let facts = ctx.file(for: id) else { continue }
                // The probe answers both questions in one pass: how many
                // channels, and which ST 429-2 configuration the file claims.
                guard let probe = try? MXFProbe.probe(url: facts.url) else { continue }
                // The CONTAINER decides, not the sentence asdcp-info prints.
                // The old test sniffed that sentence for "atmos", which worked
                // by accident: it is human-readable text no standard fixes,
                // and it says nothing at all about an IAB track. The label is
                // kept as a fallback for the one case the container cannot
                // answer — a file we could not open at all.
                let immersive = DCPImmersiveAudio.kind(of: facts.url) != nil
                    || MXFProbe.isImmersiveAudio(probe.essenceTypeLabel)
                // An Atmos track is a sound asset with no PCM descriptor;
                // recording it keeps a rule from mistaking its absence from
                // the PCM facts for a missing sound track.
                if immersive {
                    out.append(.init(assetID: id, relativePath: facts.relativePath,
                                     channelCount: 0, channelAssignment: nil,
                                     sampleRateHz: 0, isImmersive: true))
                    continue
                }
                guard let channels = MXFProbe.channelCount(probe.rawOutput) else { continue }
                out.append(.init(assetID: id,
                                 relativePath: facts.relativePath,
                                 channelCount: channels,
                                 channelAssignment: MXFProbe.channelAssignment(probe.rawOutput),
                                 sampleRateHz: MXFProbe.samplingRate(probe.rawOutput) ?? 0))
            }
        }
        return out
    }

    /// The subtitle document inside a timed-text track file, unwrapping the
    /// 429-5 MXF when that is the container. Nil for anything we cannot read
    /// as subtitle XML — encrypted essence, non-MXF non-XML bytes, files too
    /// large to be a legal timed-text track.
    static func timedTextXML(at url: URL, size: UInt64) -> Data? {
        // RDD 52 §7.2.1 caps a timed-text track at 115 MB; past that this is
        // not something to slurp for one metadata field.
        guard size < 128 * 1024 * 1024 else { return nil }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        guard let head = try? handle.read(upToCount: 4) else {
            try? handle.close()
            return nil
        }
        try? handle.close()
        // A SMPTE UL prefix means 429-5 MXF; anything else gets one chance as
        // a standalone subtitle XML (the InterOp packaging).
        if Array(head) == [0x06, 0x0E, 0x2B, 0x34] {
            return try? MXFKLVReader.extractSubtitleXML(from: url)
        }
        guard let data = try? Data(contentsOf: url), isSubtitleXML(data) else { return nil }
        return data
    }

    /// A standalone subtitle document: SMPTE's `<SubtitleReel>` or InterOp's
    /// `<DCSubtitle>`, optionally behind an XML declaration and a BOM.
    static func isSubtitleXML(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .utf16LittleEndian) else { return false }
        return text.contains("<SubtitleReel") || text.contains("<DCSubtitle")
    }

    /// The text of the first `<element>…</element>` in an XML document, or
    /// nil. Deliberately a string scan rather than a parse: the document came
    /// out of an essence container and a full parse failure must not cost us
    /// the one field we came for.
    static func firstElementText(_ xml: Data, _ element: String) -> String? {
        guard let text = String(data: xml, encoding: .utf8)
                ?? String(data: xml, encoding: .utf16LittleEndian) else { return nil }
        guard let open = text.range(of: "<\(element)>"),
              let close = text[open.upperBound...].range(of: "</\(element)>") else { return nil }
        let value = text[open.upperBound..<close.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
