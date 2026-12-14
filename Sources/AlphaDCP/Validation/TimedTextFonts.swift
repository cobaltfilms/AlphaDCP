import Foundation
import AlphaSubCore
import AlphaSubDCPRead

// MARK: - The font a package ships, against the text it has to draw
//
// A DCP carries its own font, and a supplier's font is usually a SUBSET: one
// language's characters, cut out of a full typeface to keep the asset small.
// Nothing in the package states which language a font was cut for, so a
// mismatched pair — a Dutch document with the English delivery's font — is
// structurally perfect and visually blank. A projector draws nothing where the
// glyph is missing.
//
// Neither ClairMeta nor our own engine looked, so the fault reached a lab as
// easyDCP's "One or more characters required by the timed text are missing in
// the Font file" AFTER a QC pass had called the package valid. That gap is
// what this closes: the check now runs where the operator runs QC.
//
// Everything here is IO — reading essence, resolving font references — because
// the rules that judge it must stay pure functions of the context.

extension PackageContext {

    /// Whether a timed-text track file's own font can draw its own text.
    ///
    /// One fact per track file the package ships, INCLUDING the ones that could
    /// not be read. "We did not look" and "we looked and it was fine" must not
    /// arrive at a rule as the same silence — that equivalence is exactly how a
    /// broken package passes QC.
    public struct TimedTextFontFact: Sendable, Equatable {

        public enum Status: String, Sendable {
            /// Document and fonts both read; `missing` is the verdict.
            case checked
            /// The document draws no text (InterOp image spots), so it asks
            /// nothing of a font.
            case noText
            /// Text, but no usable font anywhere — nothing to draw it with.
            case noFont
            /// Encrypted with a key we do not hold, or not parseable as a
            /// subtitle document. Nothing can be said about it.
            case unreadable
        }

        /// The CPL asset id of the timed-text track file.
        public var assetID: UUID?
        /// Path relative to the package root, as the ASSETMAP gave it.
        public var relativePath: String
        public var cplID: UUID?
        public var reelIndex: Int?
        /// The CPL's `Language` for this track, when it states one — the fastest
        /// way for an operator to see WHICH language got the wrong font.
        public var language: String?
        public var status: Status
        /// Font references the document declares (`LoadFont`), by id or URI.
        public var declaredFonts: [String]
        /// Fonts actually found and readable as fonts.
        public var resolvedFontCount: Int
        /// Declared references that resolved to nothing in the package.
        public var unresolvedFonts: [String]
        /// Characters no available font can draw, in first-use order.
        public var missing: [String]
        /// How many lines of the document need one.
        public var occurrences: Int
        /// The first line that needs one, so the operator can see it on screen.
        public var firstText: String?

        public init(assetID: UUID?, relativePath: String, cplID: UUID? = nil,
                    reelIndex: Int? = nil, language: String? = nil,
                    status: Status, declaredFonts: [String] = [],
                    resolvedFontCount: Int = 0, unresolvedFonts: [String] = [],
                    missing: [String] = [], occurrences: Int = 0,
                    firstText: String? = nil) {
            self.assetID = assetID
            self.relativePath = relativePath
            self.cplID = cplID
            self.reelIndex = reelIndex
            self.language = language
            self.status = status
            self.declaredFonts = declaredFonts
            self.resolvedFontCount = resolvedFontCount
            self.unresolvedFonts = unresolvedFonts
            self.missing = missing
            self.occurrences = occurrences
            self.firstText = firstText
        }
    }
}

extension PackageContextBuilder {

    /// One pass over every timed-text track file the package ships, producing
    /// both fact families: the IssueDate hidden inside the essence, and whether
    /// the fonts cover the text.
    ///
    /// Together because they read the same bytes. A subtitle track file is
    /// capped at 115 MB by RDD 52 and is usually a few hundred kilobytes, but
    /// reading it twice for two facts is still a read nobody asked for.
    static func extractTimedText(_ ctx: PackageContext)
        -> (issueDates: [PackageContext.TimedTextFact],
            fonts: [PackageContext.TimedTextFontFact]) {

        var seen: Set<UUID> = []
        var issueDates: [PackageContext.TimedTextFact] = []
        var fonts: [PackageContext.TimedTextFontFact] = []

        for cpl in ctx.cpls {
            for (reel, asset) in cpl.trackFileAssets where asset.kind.isTimedText {
                guard let id = asset.id, seen.insert(id).inserted,
                      let facts = ctx.file(for: id) else { continue }

                let read = readTimedText(at: facts.url, size: facts.size,
                                         contentKeys: ctx.options.contentKeys)

                if let xml = read.xml {
                    issueDates.append(.init(assetID: id,
                                            relativePath: facts.relativePath,
                                            issueDate: firstElementText(xml, "IssueDate")))
                }

                fonts.append(fontFact(id: id, facts: facts, cpl: cpl, reel: reel,
                                      language: asset.language, read: read, ctx: ctx))
            }
        }
        return (issueDates, fonts)
    }

    /// What one read of a track file yielded. `xml` nil means the bytes are not
    /// a subtitle document we can see — encrypted, or not timed text at all.
    struct TimedTextRead {
        var xml: Data?
        /// Font clips carried INSIDE the container (SMPTE 429-5).
        var embeddedFonts: [Data] = []
        /// True when the document came out of an MXF, so its font references
        /// are satisfied by the embedded clips rather than by sibling files.
        var wasWrapped = false
    }

    static func readTimedText(at url: URL, size: UInt64,
                              contentKeys: [Data]) -> TimedTextRead {
        // RDD 52 §7.2.1 caps a timed-text track at 115 MB; past that this is
        // not something to slurp.
        guard size < 128 * 1024 * 1024 else { return TimedTextRead() }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return TimedTextRead() }
        let head = try? handle.read(upToCount: 4)
        try? handle.close()

        if head.map(Array.init) == [0x06, 0x0E, 0x2B, 0x34] {
            // Plaintext first, then every key the operator has loaded. The KLV
            // reader is a walker, not a decryptor: handed the wrong key it
            // returns ciphertext quite happily, so each attempt has to be
            // validated as a document before it counts.
            for key in [nil] + contentKeys.map(Optional.some) {
                guard let resources = try? MXFKLVReader.extractTimedTextResources(
                        from: url, contentKey: key),
                      DCPSubtitleAssetAudit.looksLikeXML(resources.xml) else { continue }
                return TimedTextRead(xml: resources.xml,
                                     embeddedFonts: resources.ancillaries,
                                     wasWrapped: true)
            }
            return TimedTextRead()
        }

        guard let data = try? Data(contentsOf: url),
              isSubtitleXML(data) else { return TimedTextRead() }
        return TimedTextRead(xml: data)
    }

    /// The coverage verdict for one track file.
    static func fontFact(id: UUID,
                         facts: PackageContext.FileFacts,
                         cpl: ParsedCPL,
                         reel: Int,
                         language: String?,
                         read: TimedTextRead,
                         ctx: PackageContext) -> PackageContext.TimedTextFontFact {

        func fact(_ status: PackageContext.TimedTextFontFact.Status,
                  declared: [String] = [], resolved: Int = 0, unresolved: [String] = [],
                  missing: [String] = [], occurrences: Int = 0, firstText: String? = nil)
            -> PackageContext.TimedTextFontFact {
            .init(assetID: id, relativePath: facts.relativePath, cplID: cpl.id,
                  reelIndex: reel, language: language, status: status,
                  declaredFonts: declared, resolvedFontCount: resolved,
                  unresolvedFonts: unresolved, missing: missing,
                  occurrences: occurrences, firstText: firstText)
        }

        guard let xml = read.xml else { return fact(.unreadable) }

        let declared = loadFontReferences(xml)
        var candidates = read.embeddedFonts
        var unresolved: [String] = []

        // A standalone document (InterOp, or a loose 428-7 XML) keeps its fonts
        // beside it as ordinary files. Resolving each reference — rather than
        // sweeping up every .ttf in the folder — is what lets a MISSING font be
        // reported as missing instead of quietly satisfied by a neighbour's.
        if !read.wasWrapped {
            for reference in declared {
                if let data = resolveFont(reference, near: facts.url, ctx: ctx) {
                    candidates.append(data)
                } else {
                    unresolved.append(reference)
                }
            }
        }

        let readable = candidates.filter { DCPFontCoverage.isReadable(fontData: $0) }
        let text = DCPSubtitleAssetAudit.documentText(xml)

        if text.isEmpty {
            return fact(.noText, declared: declared, resolved: readable.count,
                        unresolved: unresolved)
        }
        guard !readable.isEmpty else {
            return fact(.noFont, declared: declared, unresolved: unresolved)
        }

        let finding = try? DCPSubtitleAssetAudit.audit(document: xml, fonts: readable,
                                                       asset: facts.url)
        guard let gap = finding ?? nil else {
            return fact(.checked, declared: declared, resolved: readable.count,
                        unresolved: unresolved)
        }
        return fact(.checked, declared: declared, resolved: readable.count,
                    unresolved: unresolved, missing: gap.missing,
                    occurrences: gap.occurrences, firstText: gap.firstText)
    }

    // MARK: Font references

    /// Every `LoadFont` the document declares, as written.
    ///
    /// SMPTE 428-7 puts the reference in the element's text (`urn:uuid:…`);
    /// InterOp puts a filename in a `URI` attribute. Both spellings appear in
    /// packages that ship, so both are read.
    static func loadFontReferences(_ xml: Data) -> [String] {
        guard let doc = try? UntrustedXML.document(data: xml),
              let root = doc.rootElement() else { return [] }
        var out: [String] = []
        func walk(_ element: XMLElement) {
            if element.localName == "LoadFont" {
                let uri = element.attribute(forName: "URI")?.stringValue
                    ?? element.attribute(forName: "uri")?.stringValue
                let inline = element.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let value = uri ?? (inline?.isEmpty == false ? inline : nil) {
                    out.append(value)
                }
            }
            for child in element.children ?? [] {
                if let child = child as? XMLElement { walk(child) }
            }
        }
        walk(root)
        return out
    }

    /// Find the bytes a `LoadFont` reference points at.
    ///
    /// Three spellings, in the order they appear in real packages: a bare file
    /// beside the document named for the font's uuid (the DLP folders labs
    /// deliver), the same uuid as an ASSETMAP asset, and a relative filename.
    static func resolveFont(_ reference: String, near document: URL,
                            ctx: PackageContext) -> Data? {
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        let bare = trimmed.hasPrefix("urn:uuid:")
            ? String(trimmed.dropFirst("urn:uuid:".count))
            : trimmed

        var candidates: [URL] = []
        let folder = document.deletingLastPathComponent()
        candidates.append(folder.appendingPathComponent(bare))
        for suffix in ["ttf", "otf", "TTF", "OTF"] {
            candidates.append(folder.appendingPathComponent("\(bare).\(suffix)"))
        }
        if let id = UUID(uuidString: bare), let file = ctx.file(for: id) {
            candidates.append(file.url)
        }
        // A filename the ASSETMAP knows by path rather than by id.
        let wanted = (bare as NSString).lastPathComponent.lowercased()
        for (_, file) in ctx.inventory
        where file.url.lastPathComponent.lowercased() == wanted {
            candidates.append(file.url)
        }

        for candidate in candidates {
            guard let values = try? candidate.resourceValues(forKeys: [.fileSizeKey]),
                  let size = values.fileSize, size > 0, size < 64 * 1024 * 1024,
                  let data = try? Data(contentsOf: candidate) else { continue }
            return data
        }
        return nil
    }
}
