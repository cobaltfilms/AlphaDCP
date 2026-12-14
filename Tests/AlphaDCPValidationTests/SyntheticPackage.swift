import Foundation
import CryptoKit
@testable import AlphaDCPValidation

// MARK: - A DCP built in a temp folder
//
// Every negative case in this suite is a *deliberately broken* package, so the
// fixtures have to be generated rather than checked in: a corrupt MXF in the
// repo is indistinguishable from an accident, and the real packages on this
// machine are read-only reference material that must never be written to.
//
// The generated package is structurally a minimal SMPTE OV: one CPL, one reel,
// picture + sound + subtitle track files with real bytes, and an ASSETMAP and
// PKL whose sizes and SHA-1s actually describe them. That is enough for every
// structure and integrity rule to have something true to check.

struct SyntheticPackage {
    let root: URL
    private(set) var assetIDs: [String: UUID] = [:]
    private(set) var fileNames: [String: String] = [:]

    static func make(named name: String = "TEST_DCP",
                     in parent: URL,
                     mutate: (inout Builder) -> Void = { _ in }) throws -> SyntheticPackage {
        var builder = Builder(name: name)
        mutate(&builder)
        return try builder.write(into: parent)
    }

    /// Knobs the tests turn to produce a specific defect.
    struct Builder {
        var name: String
        /// Track files: label → payload bytes.
        var tracks: [(label: String, kind: String, bytes: Data)] = [
            ("picture", "MainPicture", Data(repeating: 0xA1, count: 4096)),
            ("sound", "MainSound", Data(repeating: 0xB2, count: 2048)),
            ("subtitle", "MainSubtitle", Data(repeating: 0xC3, count: 1024)),
        ]
        /// Emit a PKL at all.
        var writePKL = true
        /// Emit a CPL at all.
        var writeCPL = true
        /// Emit an ASSETMAP at all.
        var writeAssetMap = true
        /// Overwrite one file's declared PKL size (label → declared bytes).
        var lieAboutSize: [String: UInt64] = [:]
        /// Overwrite one file's declared PKL hash (label → base64).
        var lieAboutHash: [String: String] = [:]
        /// Truncate the named CPL/PKL/ASSETMAP to this many bytes after
        /// writing, producing genuinely malformed XML.
        var truncateXML: [String: Int] = [:]
        /// Delete these track files from disk after the XML is written.
        var deleteTracks: Set<String> = []
        /// Write ids as bare UUIDs rather than urn:uuid URNs.
        var bareUUIDs = false
        /// The IssueDate written into the CPL, PKL and ASSETMAP. Defaults to
        /// the clean form — UTC with a numeric `+00:00` zone — so unrelated
        /// fixtures raise no IssueDate finding; tests override it with a
        /// non-zero offset or a `Z` to exercise the rule.
        var issueDate = "2026-08-10T12:00:00+00:00"
        /// Declare the RDD 52 Bv2.1 profile in the CPL metadata.
        var declaresBv21 = false
        /// Reference the track from the CPL but ship none of it — no file, no
        /// PKL entry, no ASSETMAP entry. That is precisely what a Version File
        /// is, so this is how the VF fixtures are built.
        var omitFromPackage: Set<String> = []
        /// `<Language>` on the subtitle asset(s). 429-7 allows it on sound and
        /// subtitle track files only, last in the sequence — which is what the
        /// naming rules compare the DCNC name against.
        var subtitleLanguage: String?
        /// ST 429-16 `<VersionNumber>` written into the CPL metadata asset —
        /// what the DCNC name's `FTR-<n>` modifier restates.
        var versionNumber: Int = 1
        /// The `EditRate`/`FrameRate` written on every track asset, so a name
        /// stating a frame rate can be checked against the picture.
        var editRate: Int = 24

        func write(into parent: URL) throws -> SyntheticPackage {
            let fm = FileManager.default
            let root = parent.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: root, withIntermediateDirectories: true)

            var pkg = SyntheticPackage(root: root)
            let cplID = UUID(), pklID = UUID(), amID = UUID(), reelID = UUID()

            func urn(_ id: UUID) -> String {
                bareUUIDs ? id.uuidString.lowercased() : "urn:uuid:\(id.uuidString.lowercased())"
            }

            // Track files first: their real bytes decide the declared sizes
            // and hashes, so nothing in the XML is invented.
            struct Written { let id: UUID; let file: String; let size: UInt64; let hash: String; let kind: String; let label: String }
            var written: [Written] = []
            for track in tracks {
                let id = UUID()
                let file = "\(track.label)_\(id.uuidString.prefix(8)).mxf"
                if !omitFromPackage.contains(track.label) {
                    try track.bytes.write(to: root.appendingPathComponent(file))
                }
                let hash = Data(Insecure.SHA1.hash(data: track.bytes)).base64EncodedString()
                written.append(Written(id: id, file: file, size: UInt64(track.bytes.count),
                                       hash: hash, kind: track.kind, label: track.label))
                pkg.assetIDs[track.label] = id
                pkg.fileNames[track.label] = file
            }

            // CPL
            let cplFile = "CPL_\(cplID.uuidString.lowercased()).xml"
            if writeCPL {
                let slots = written.map { w in
                    let language = (w.kind == "MainSubtitle" ? subtitleLanguage : nil)
                        .map { "\n            <Language>\($0)</Language>" } ?? ""
                    return """
                          <\(w.kind)>
                            <Id>\(urn(w.id))</Id>
                            <EditRate>\(editRate) 1</EditRate>
                            <IntrinsicDuration>240</IntrinsicDuration>
                            <EntryPoint>0</EntryPoint>
                            <Duration>240</Duration>
                            <Hash>\(w.hash)</Hash>\(language)
                          </\(w.kind)>
                    """
                }.joined(separator: "\n")
                let bv21 = declaresBv21 ? """
                          <ExtensionMetadataList>
                            <meta:ExtensionMetadata scope="http://isdcf.com/ns/cplmd/app">
                              <meta:Name>Application</meta:Name>
                              <meta:PropertyList>
                                <meta:Property>
                                  <meta:Name>DCP Constraints Profile</meta:Name>
                                  <meta:Value>SMPTE-RDD-52:2020-Bv2.1</meta:Value>
                                </meta:Property>
                              </meta:PropertyList>
                            </meta:ExtensionMetadata>
                          </ExtensionMetadataList>
                """ : ""
                let cpl = """
                <?xml version="1.0" encoding="UTF-8"?>
                <CompositionPlaylist xmlns="http://www.smpte-ra.org/schemas/429-7/2006/CPL" \
                xmlns:meta="http://www.smpte-ra.org/schemas/429-16/2014/CPL-Metadata">
                  <Id>\(urn(cplID))</Id>
                  <AnnotationText>\(name)</AnnotationText>
                  <IssueDate>\(issueDate)</IssueDate>
                  <Issuer>AlphaDCP tests</Issuer>
                  <Creator>AlphaDCP tests</Creator>
                  <ContentTitleText>\(name)</ContentTitleText>
                  <ContentKind>feature</ContentKind>
                  <ReelList>
                    <Reel>
                      <Id>\(urn(reelID))</Id>
                      <AssetList>
                \(slots)
                        <meta:CompositionMetadataAsset>
                          <Id>\(urn(UUID()))</Id>
                          <meta:VersionNumber>\(versionNumber)</meta:VersionNumber>
                \(bv21)
                        </meta:CompositionMetadataAsset>
                      </AssetList>
                    </Reel>
                  </ReelList>
                </CompositionPlaylist>
                """
                try cpl.write(to: root.appendingPathComponent(cplFile), atomically: true, encoding: .utf8)
            }
            let cplBytes = (try? Data(contentsOf: root.appendingPathComponent(cplFile))) ?? Data()

            // PKL — describes the track files and the CPL itself.
            let pklFile = "PKL_\(pklID.uuidString.lowercased()).xml"
            var pklEntries: [(id: UUID, file: String, size: UInt64, hash: String, type: String)] = []
            for w in written where !omitFromPackage.contains(w.label) {
                pklEntries.append((w.id, w.file,
                                   lieAboutSize[w.label] ?? w.size,
                                   lieAboutHash[w.label] ?? w.hash,
                                   "application/mxf"))
            }
            if writeCPL {
                pklEntries.append((cplID, cplFile, UInt64(cplBytes.count),
                                   Data(Insecure.SHA1.hash(data: cplBytes)).base64EncodedString(),
                                   "text/xml"))
            }
            if writePKL {
                let assets = pklEntries.map { e in
                    """
                        <Asset>
                          <Id>\(urn(e.id))</Id>
                          <Hash>\(e.hash)</Hash>
                          <Size>\(e.size)</Size>
                          <Type>\(e.type)</Type>
                        </Asset>
                    """
                }.joined(separator: "\n")
                let pkl = """
                <?xml version="1.0" encoding="UTF-8"?>
                <PackingList xmlns="http://www.smpte-ra.org/schemas/429-8/2007/PKL">
                  <Id>\(urn(pklID))</Id>
                  <AnnotationText>\(name)</AnnotationText>
                  <IssueDate>\(issueDate)</IssueDate>
                  <Issuer>AlphaDCP tests</Issuer>
                  <Creator>AlphaDCP tests</Creator>
                  <AssetList>
                \(assets)
                  </AssetList>
                </PackingList>
                """
                try pkl.write(to: root.appendingPathComponent(pklFile), atomically: true, encoding: .utf8)
            }
            let pklBytes = (try? Data(contentsOf: root.appendingPathComponent(pklFile))) ?? Data()

            // ASSETMAP — places everything, PKL flagged.
            if writeAssetMap {
                var entries: [(id: UUID, file: String, size: UInt64, isPKL: Bool)] =
                    written.filter { !omitFromPackage.contains($0.label) }
                        .map { ($0.id, $0.file, $0.size, false) }
                if writeCPL { entries.append((cplID, cplFile, UInt64(cplBytes.count), false)) }
                if writePKL { entries.append((pklID, pklFile, UInt64(pklBytes.count), true)) }
                let assets = entries.map { e in
                    """
                        <Asset>
                          <Id>\(urn(e.id))</Id>\(e.isPKL ? "\n      <PackingList>true</PackingList>" : "")
                          <ChunkList>
                            <Chunk>
                              <Path>\(e.file)</Path>
                              <VolumeIndex>1</VolumeIndex>
                              <Offset>0</Offset>
                              <Length>\(e.size)</Length>
                            </Chunk>
                          </ChunkList>
                        </Asset>
                    """
                }.joined(separator: "\n")
                let am = """
                <?xml version="1.0" encoding="UTF-8"?>
                <AssetMap xmlns="http://www.smpte-ra.org/schemas/429-9/2007/AM">
                  <Id>\(urn(amID))</Id>
                  <AnnotationText>\(name)</AnnotationText>
                  <Creator>AlphaDCP tests</Creator>
                  <VolumeCount>1</VolumeCount>
                  <IssueDate>\(issueDate)</IssueDate>
                  <Issuer>AlphaDCP tests</Issuer>
                  <AssetList>
                \(assets)
                  </AssetList>
                </AssetMap>
                """
                try am.write(to: root.appendingPathComponent("ASSETMAP.xml"),
                             atomically: true, encoding: .utf8)
            }

            // Post-write damage.
            for (which, bytes) in truncateXML {
                let file: String
                switch which {
                case "CPL": file = cplFile
                case "PKL": file = pklFile
                default: file = "ASSETMAP.xml"
                }
                let url = root.appendingPathComponent(file)
                if let data = try? Data(contentsOf: url) {
                    try data.prefix(bytes).write(to: url)
                }
            }
            for label in deleteTracks {
                if let file = pkg.fileNames[label] {
                    try? fm.removeItem(at: root.appendingPathComponent(file))
                }
            }
            return pkg
        }
    }

    /// Flips one byte in a track file, leaving its size intact — the corruption
    /// only a hash can find.
    func corruptTrack(_ label: String) throws {
        guard let file = fileNames[label] else { return }
        let url = root.appendingPathComponent(file)
        var data = try Data(contentsOf: url)
        guard !data.isEmpty else { return }
        data[data.count / 2] ^= 0xFF
        try data.write(to: url)
    }

    /// Shortens a track file, which both the size and the hash rule should see.
    func truncateTrack(_ label: String, to bytes: Int) throws {
        guard let file = fileNames[label] else { return }
        let url = root.appendingPathComponent(file)
        let data = try Data(contentsOf: url)
        try data.prefix(bytes).write(to: url)
    }
}

/// A temp directory that cleans itself up.
final class TempDir {
    let url: URL
    init() {
        url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("alphadcp-validation-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
}
