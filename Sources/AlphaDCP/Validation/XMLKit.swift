import Foundation
import AlphaSubCore

// MARK: - Namespace-agnostic XML access
//
// A deliberately small local copy of the accessors `DCPPackageReader` uses.
// Local rather than shared because the validator's needs diverge from the
// reader's on exactly the point that matters here: the reader may assume it is
// looking at a well-formed package (it only ever runs on one it already
// opened), while every accessor below has to survive a file that is truncated,
// mis-encoded, or not the document it claims to be.
//
// Namespace-agnostic on purpose. DCP XML in the wild carries five different
// namespace URIs for the same element depending on the year the authoring tool
// was written, and a validator that missed a CPL's `Id` because the package
// used the 2010 namespace would report a spectacular false failure.

/// Why a document could not be turned into a parsed structure.
///
/// It is an `Error` only because `Result` requires one — nothing ever throws
/// it. The whole point of the parse layer is that a failure is a sentence to
/// put in a report, and `reason` is that sentence, phrased to complete "The
/// ASSETMAP …".
struct ParseFailure: Error, Sendable, Equatable {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}

enum XMLKit {

    /// Loads a document, mapping every failure mode to a message rather than
    /// an error type — the caller turns it into a finding.
    static func load(_ url: URL) -> Result<XMLDocument, ParseFailure> {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            return .failure(ParseFailure("cannot be read: \(error.localizedDescription)"))
        }
        guard !data.isEmpty else { return .failure(ParseFailure("is empty")) }
        do {
            // A DCP is untrusted input from a stranger's hard drive: no DTD,
            // no entities (external ones are the classic XXE, internal ones
            // expand without limit), and no legitimate DCP XML needs either.
            let doc = try UntrustedXML.document(data: data)
            guard doc.rootElement() != nil else { return .failure(ParseFailure("has no root element")) }
            return .success(doc)
        } catch {
            return .failure(ParseFailure("is not well-formed XML: \(error.localizedDescription)"))
        }
    }

    /// Every descendant element with this local name, at any depth.
    static func descendants(of node: XMLElement?, _ local: String) -> [XMLElement] {
        guard let node else { return [] }
        var out: [XMLElement] = []
        for child in node.children ?? [] {
            guard let elem = child as? XMLElement else { continue }
            if elem.localName == local { out.append(elem) }
            out.append(contentsOf: descendants(of: elem, local))
        }
        return out
    }

    /// The first DIRECT child element with this local name.
    static func child(_ elem: XMLElement?, _ local: String) -> XMLElement? {
        for c in elem?.children ?? [] {
            if let e = c as? XMLElement, e.localName == local { return e }
        }
        return nil
    }

    /// Direct children with this local name, in document order.
    static func children(_ elem: XMLElement?, _ local: String) -> [XMLElement] {
        (elem?.children ?? []).compactMap { $0 as? XMLElement }.filter { $0.localName == local }
    }

    /// Trimmed text of the first direct child with this local name.
    static func text(_ elem: XMLElement?, _ local: String) -> String? {
        guard let s = child(elem, local)?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    /// Trimmed own text of an element.
    static func text(_ elem: XMLElement?) -> String? {
        guard let s = elem?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !s.isEmpty else { return nil }
        return s
    }

    static func int(_ elem: XMLElement?, _ local: String) -> Int? {
        text(elem, local).flatMap { Int($0) }
    }

    static func uint64(_ elem: XMLElement?, _ local: String) -> UInt64? {
        text(elem, local).flatMap { UInt64($0) }
    }

    /// `urn:uuid:xxxx…` → UUID. Tolerates a bare UUID and stray whitespace,
    /// because both occur in real packages and neither is worth refusing to
    /// parse over — the *rule* that the form must be `urn:uuid:` is a separate
    /// finding, not a parse failure.
    static func uuid(_ s: String?) -> UUID? {
        guard let s else { return nil }
        let bare = s.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "urn:uuid:", with: "", options: .caseInsensitive)
        return UUID(uuidString: bare)
    }

    static func uuid(_ elem: XMLElement?, _ local: String) -> UUID? {
        uuid(text(elem, local))
    }

    /// `"24 1"` → (24, 1). Returns nil rather than a default: a validator that
    /// silently substituted 24 fps for an unparseable edit rate would pass a
    /// package precisely because it was broken.
    static func rate(_ s: String?) -> (num: Int, den: Int)? {
        guard let s else { return nil }
        let parts = s.split(whereSeparator: { $0 == " " || $0 == "\t" }).compactMap { Int($0) }
        if parts.count == 2, parts[1] > 0 { return (parts[0], parts[1]) }
        if parts.count == 1 { return (parts[0], 1) }
        return nil
    }

    /// The union of the root element's namespace URIs — enough to tell SMPTE
    /// from InterOp without committing to one exact schema year.
    static func namespaceBlob(_ root: XMLElement?) -> String {
        guard let root else { return "" }
        var parts = root.namespaces?.compactMap(\.stringValue) ?? []
        if let uri = root.uri { parts.append(uri) }
        return parts.joined(separator: " ")
    }
}
