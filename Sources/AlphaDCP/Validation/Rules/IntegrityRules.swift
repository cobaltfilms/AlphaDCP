import Foundation
import CryptoKit

// MARK: - Asset integrity (ST 429-8 §5, ST 429-9)
//
// The three questions a lab actually asks: is every file here, is it the size
// it says it is, and does it hash to what the PKL claims. Everything else in a
// validator is about whether the package is *legal*; this is about whether it
// is *intact*, which is the failure a drive copy or a truncated upload
// produces and the one an operator can do nothing about except detect.
//
// The reader has always harvested PKL hashes (so copy-mode export need not
// re-hash multi-GB MXFs) but never compared them, and never read `Size` at
// all. These rules close that.

/// How much hashing to do. Hashing a feature DCP means reading every byte of
/// several hundred gigabytes, so this is a real choice and not a tuning knob:
/// `.smallFilesOnly` is the fast pre-flight (it still catches every XML, every
/// font and every subtitle track file), `.all` is the delivery check.
public enum HashPolicy: Sendable, Equatable {
    case none
    case smallFilesOnly(maxBytes: UInt64)
    case all

    public static let defaultSmallFileLimit: UInt64 = 1 * 1024 * 1024

    func shouldHash(size: UInt64) -> Bool {
        switch self {
        case .none: return false
        case .all: return true
        case .smallFilesOnly(let max): return size <= max
        }
    }
}

public struct ValidationOptions: Sendable {
    public var hashPolicy: HashPolicy
    /// Rule ids to skip entirely.
    public var suppressedRules: Set<String>
    /// Unwrap timed-text track files to inspect the subtitle XML inside —
    /// its IssueDate is checked, the one IssueDate no XML file of the
    /// package shows. Only the XML essence value is read (kilobytes, even
    /// on a 200 GB package), but it does touch essence, so the
    /// structure-only `.quick` preset leaves it off.
    public var inspectTimedTextEssence: Bool
    /// Read each sound track file's descriptor — channel count and channel
    /// assignment — so the CPL's claims about the audio can be checked against
    /// the audio. Reads only the MXF header, not the essence.
    ///
    /// Without it, "the CPL says 5.1 and the file has eight channels" is
    /// invisible: nothing else in the package states the channel count, and
    /// that mismatch has shipped.
    public var inspectSoundEssence: Bool
    /// Content keys to try when a track file is 429-6 encrypted, so its
    /// subtitle document and fonts can be inspected rather than skipped.
    ///
    /// Without them an encrypted package's timed text is reported as
    /// "not checked" — never as passed. A QC that cannot see inside an asset
    /// must say so, because the alternative is what happened: a package called
    /// valid here and failed at the lab.
    public var contentKeys: [Data]
    /// How many JPEG 2000 frames of each picture track file to open and check
    /// against the cinema profile. Off unless asked for: even a probe reads
    /// essence, and the callers that only want structure (import, the font
    /// pass) should not pay for it.
    public var j2kScan: J2KScanDepth
    /// Read each picture track file's MXF header — operational pattern,
    /// wrapping, descriptor and JPEG 2000 sub-descriptor — and its first
    /// essence element key. Header only, no key needed even when encrypted.
    public var inspectPictureDescriptor: Bool

    public init(hashPolicy: HashPolicy = .smallFilesOnly(maxBytes: HashPolicy.defaultSmallFileLimit),
                suppressedRules: Set<String> = [],
                inspectTimedTextEssence: Bool = true,
                inspectSoundEssence: Bool = true,
                contentKeys: [Data] = [],
                j2kScan: J2KScanDepth = .none,
                inspectPictureDescriptor: Bool = true) {
        self.hashPolicy = hashPolicy
        self.suppressedRules = suppressedRules
        self.inspectTimedTextEssence = inspectTimedTextEssence
        self.inspectSoundEssence = inspectSoundEssence
        self.contentKeys = contentKeys
        self.j2kScan = j2kScan
        self.inspectPictureDescriptor = inspectPictureDescriptor
    }

    /// Everything, including hashing multi-gigabyte essence and reading every
    /// picture frame.
    public static let thorough = ValidationOptions(hashPolicy: .all, j2kScan: .all)
    /// Structure only — no byte ever read from an MXF.
    public static let quick = ValidationOptions(hashPolicy: .none,
                                                inspectTimedTextEssence: false,
                                                inspectSoundEssence: false,
                                                inspectPictureDescriptor: false)
}

enum IntegrityRules {
    static var all: [ValidationRule] {
        [
            AssetsExist(),
            SizesMatchPKL(),
            ChunkLengthsMatch(),
            ChunkSemantics(),
            HashesMatch(),
        ]
    }

    /// ST 429-9: every path the ASSETMAP gives resolves to a file.
    struct AssetsExist: ValidationRule {
        let id = "ST429-9-ASSET-PRESENT"
        let clause = "SMPTE ST 429-9 §6"
        let name = "Every ASSETMAP path exists on disk"
        let scope = RuleScope.assetMap
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool { ctx.assetMap != nil }

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []
            for asset in ctx.assetMap?.assets ?? [] {
                for chunk in asset.chunks {
                    let rel = ctx.normalize(chunk.path)
                    guard ctx.inventory[rel] == nil else { continue }
                    out.append(Finding(
                        ruleID: id, clause: clause, severity: .error,
                        message: "The ASSETMAP lists \"\(chunk.path)\", which is not in the package.",
                        detail: asset.id.map { "Asset \(shortID($0))" },
                        assetPath: chunk.path))
                }
            }
            return out
        }
    }

    /// ST 429-8 §5: the PKL's `Size` is the file's size in bytes. A mismatch
    /// is almost always a truncated copy, and it is the cheapest possible
    /// detection of one — no hashing required.
    struct SizesMatchPKL: ValidationRule {
        let id = "ST429-8-SIZE"
        let clause = "SMPTE ST 429-8 §5"
        let name = "File sizes match the packing list"
        let scope = RuleScope.pkl
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool { !ctx.pkls.isEmpty && ctx.assetMap != nil }

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []
            for pkl in ctx.pkls {
                for asset in pkl.assets {
                    guard let assetID = asset.id, let declared = asset.size else { continue }
                    guard let file = ctx.file(for: assetID) else { continue }
                    guard file.size != declared else { continue }
                    out.append(Finding(
                        ruleID: id, clause: clause, severity: .error,
                        message: "\(file.relativePath) is \(byteCount(file.size)) but the packing list says \(byteCount(declared)).",
                        detail: "Declared \(declared) bytes, found \(file.size) bytes — a difference of \(signedBytes(Int64(file.size) - Int64(declared))). A short file is usually an interrupted copy.",
                        assetPath: file.relativePath))
                }
            }
            return out
        }
    }

    /// ST 429-9: a chunk's `Length` is that chunk's byte count. Single-chunk
    /// assets — which is everything in practice — must therefore equal the
    /// file size.
    struct ChunkLengthsMatch: ValidationRule {
        let id = "ST429-9-CHUNK-LENGTH"
        let clause = "SMPTE ST 429-9 §6"
        let name = "ASSETMAP chunk lengths match the files"
        let scope = RuleScope.assetMap
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool { ctx.assetMap != nil }

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []
            for asset in ctx.assetMap?.assets ?? [] {
                guard asset.chunks.count == 1, let chunk = asset.chunks.first,
                      let declared = chunk.length else { continue }
                let rel = ctx.normalize(chunk.path)
                guard let file = ctx.inventory[rel], file.size != declared else { continue }
                out.append(Finding(
                    ruleID: id, clause: clause, severity: .error,
                    message: "The ASSETMAP gives \(rel) a length of \(byteCount(declared)) but the file is \(byteCount(file.size)).",
                    assetPath: rel))
            }
            return out
        }
    }

    /// ST 429-9: a single-volume package indexes volume 1 and starts every
    /// chunk at offset 0. Multi-chunk assets are legal and vanishingly rare;
    /// we do not fail them, but we say so, because nothing downstream of us
    /// (including our own reader) handles them.
    struct ChunkSemantics: ValidationRule {
        let id = "ST429-9-CHUNK-SEMANTICS"
        let clause = "SMPTE ST 429-9 §6"
        let name = "ASSETMAP chunk offsets and volume indices are conformant"
        let scope = RuleScope.assetMap
        let severity = Severity.warning

        func applies(to ctx: PackageContext) -> Bool { ctx.assetMap != nil }

        func check(_ ctx: PackageContext) -> [Finding] {
            guard let map = ctx.assetMap else { return [] }
            var out: [Finding] = []
            let volumeCount = map.volumeCount ?? 1

            for asset in map.assets {
                if asset.chunks.isEmpty, let assetID = asset.id {
                    out.append(Finding(
                        ruleID: id, clause: clause, severity: .error,
                        message: "ASSETMAP asset \(shortID(assetID)) has no chunk list, so nothing places it on disk."))
                    continue
                }
                if asset.chunks.count > 1 {
                    out.append(Finding(
                        ruleID: id, clause: clause, severity: .warning,
                        message: "\(asset.chunks[0].path) is split across \(asset.chunks.count) chunks.",
                        detail: "Multi-chunk assets are legal but almost never produced. Many players — including this one — read only the first chunk.",
                        assetPath: asset.chunks[0].path))
                }
                for chunk in asset.chunks {
                    if let offset = chunk.offset, offset != 0 {
                        out.append(Finding(
                            ruleID: id, clause: clause, severity: .warning,
                            message: "\(chunk.path) declares a non-zero chunk offset (\(offset)).",
                            assetPath: chunk.path))
                    }
                    if let volume = chunk.volumeIndex, volume < 1 || volume > volumeCount {
                        out.append(Finding(
                            ruleID: id, clause: clause, severity: .error,
                            message: "\(chunk.path) sits on volume \(volume), but the ASSETMAP declares \(volumeCount) volume(s).",
                            assetPath: chunk.path))
                    }
                }
            }
            return out
        }
    }

    /// ST 429-8 §5: the PKL hash is the base64 SHA-1 of the whole file.
    ///
    /// This is the only rule in the engine whose cost is proportional to the
    /// package size, which is why it is governed by `HashPolicy` and why a
    /// skipped hash is reported rather than passed over — "hashes verified"
    /// and "hashes not checked" must never look the same in a report.
    struct HashesMatch: ValidationRule {
        let id = "ST429-8-HASH"
        let clause = "SMPTE ST 429-8 §5"
        let name = "File hashes match the packing list"
        let scope = RuleScope.pkl
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool {
            ctx.options.hashPolicy != .none && !ctx.pkls.isEmpty && ctx.assetMap != nil
        }

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []
            var skipped: [String] = []
            for pkl in ctx.pkls {
                for asset in pkl.assets {
                    guard let assetID = asset.id, let declared = asset.hash else { continue }
                    guard let file = ctx.file(for: assetID) else { continue }
                    guard ctx.options.hashPolicy.shouldHash(size: file.size) else {
                        skipped.append(file.relativePath)
                        continue
                    }
                    guard let computed = AssetHasher.sha1Base64(of: file.url) else {
                        out.append(Finding(
                            ruleID: id, clause: clause, severity: .warning,
                            message: "\(file.relativePath) could not be read for hashing.",
                            assetPath: file.relativePath))
                        continue
                    }
                    guard computed != declared.trimmingCharacters(in: .whitespacesAndNewlines) else { continue }
                    out.append(Finding(
                        ruleID: id, clause: clause, severity: .error,
                        message: "\(file.relativePath) does not match its packing-list hash.",
                        detail: "Packing list: \(declared)\nComputed:     \(computed)\n\nThe file is not the one the packing list describes — it has been altered, or the copy is corrupt.",
                        assetPath: file.relativePath))
                }
            }
            if !skipped.isEmpty {
                out.append(Finding(
                    ruleID: id, clause: clause, severity: .info,
                    message: "\(skipped.count) large asset(s) were not hashed.",
                    detail: "Hashing was limited to small files. Run a thorough check to verify:\n" + skipped.sorted().joined(separator: "\n")))
            }
            return out
        }
    }
}

// MARK: - Hashing

enum AssetHasher {
    /// Streaming SHA-1 over a file, base64-encoded as ST 429-8 writes it.
    ///
    /// SHA-1 is not a security choice here — ST 429-8 specifies it, so a
    /// validator that used anything else would compare against nothing.
    /// Streamed in 4 MiB blocks so hashing a 200 GB picture track costs 4 MiB
    /// of memory rather than 200 GB. The autoreleasepool is not decorative:
    /// FileHandle reads are autoreleased Objective-C objects, and one long
    /// synchronous loop drains no pool — without it the "streamed" hash
    /// retains every block and a thorough check swaps the machine to a halt.
    static func sha1Base64(of url: URL, blockSize: Int = 4 * 1024 * 1024) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = Insecure.SHA1()
        while true {
            let chunk: Data?
            do {
                chunk = try autoreleasepool(invoking: { try handle.read(upToCount: blockSize) })
            } catch {
                return nil
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return Data(hasher.finalize()).base64EncodedString()
    }
}

// MARK: - Formatting helpers

func byteCount(_ n: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file)
}

func signedBytes(_ n: Int64) -> String {
    (n < 0 ? "−" : "+") + ByteCountFormatter.string(fromByteCount: abs(n), countStyle: .file)
}
