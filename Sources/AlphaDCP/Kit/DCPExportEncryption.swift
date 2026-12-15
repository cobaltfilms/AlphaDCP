import Foundation
import AlphaSubCore
import AlphaSubDCPNaming
import AlphaSubDCPRead
import AlphaSubDCPWrite

// MARK: - Encryption at export
//
// Whether the package an export writes is encrypted, and what that covers.
//
// The choice itself is ONE stored fact: `DCPPackagingOptions.encrypt`, saved
// with the project (it has been in the format since the first `.alphadcp`).
// The main window's "Encrypt DCP at Export", the badges on the assets and the
// CPLs, the export window's toggle and the planner all read it through this
// type, so none of them can say "encrypted" while another says "clear".
//
// The export window used to keep its own per-Mac switch instead, and showed it
// only for SMPTE AND once Rewrap MXF had been picked — an OV opened on the
// default Copy MXF offered no encryption anywhere. Here the choice comes first
// and the media mode follows it: asking for encryption is what makes the
// export rewrap, the way a Bv2.1 profile already does.
//
// What the writer can do decides the vocabulary. `DCPPackageWriter.Request`
// has one `encrypt` flag for the whole package and encrypts every track file
// the package WRITES; there is no per-asset or per-kind choice to offer.

public struct DCPExportEncryption: Equatable, Sendable {

    /// Which essence the package will encrypt.
    public enum Coverage: Equatable, Sendable {
        /// Nothing: not asked for, or asked for and not possible.
        case none
        /// Picture, sound and subtitles: an OV, rewrapped or encoded.
        case allEssence
        /// The subtitle track files only. A Version File writes no picture or
        /// sound (they stay in the OV it references), and an OV with no
        /// composition has none to write.
        case subtitlesOnly
    }

    /// Why a requested encryption cannot happen.
    public enum Refusal: Equatable, Sendable {
        /// ST 429-6 encryption is SMPTE only; the writer ignores the flag for
        /// InterOp, which would ship clear essence under a request for the
        /// opposite.
        case interop
    }

    /// The operator's choice, as stored in the project.
    public let requested: Bool
    public let coverage: Coverage
    /// Set when `requested` is true and the package cannot honour it. An
    /// export in that state is refused, not quietly written in the clear.
    public let refusal: Refusal?
    /// Requested and possible, but the package writes no track file the
    /// choice applies to: a VF (or a subtitle-only OV) with no subtitle.
    /// Nothing new in it is encrypted.
    public let nothingToEncrypt: Bool
    /// Requested for a VF whose OV's picture or sound is encrypted: whatever
    /// the VF writes, its CPL references encrypted track files and needs its
    /// own KDM, so the request stays encrypting and the writer records the
    /// OV's keys against the VF's CPL in its key file. Without it a VF with
    /// no subtitle of its own lost its key file.
    public let carriesReferencedKeys: Bool

    /// - Parameters:
    ///   - isVersionFile: the export writes a VF (it references an OV).
    ///   - hasComposition: there is a composition whose picture and sound an
    ///     OV carries. Without one an OV is subtitles only.
    ///   - writesOwnEssence: for a package that can only encrypt what it
    ///     writes itself (a VF, a subtitle-only OV), whether it writes any
    ///     track file at all — a subtitle, or a generated silent sound.
    ///   - referencesEncryptedEssence: the picture or sound a VF references
    ///     carries a key id.
    public init(requested: Bool, standard: DCPStandard,
                isVersionFile: Bool, hasComposition: Bool,
                writesOwnEssence: Bool = true,
                referencesEncryptedEssence: Bool = false) {
        self.requested = requested
        guard requested else {
            coverage = .none
            refusal = nil
            nothingToEncrypt = false
            carriesReferencedKeys = false
            return
        }
        guard standard == .smpte else {
            coverage = .none
            refusal = .interop
            nothingToEncrypt = false
            carriesReferencedKeys = false
            return
        }
        refusal = nil
        if isVersionFile || !hasComposition {
            coverage = writesOwnEssence ? .subtitlesOnly : .none
            nothingToEncrypt = !writesOwnEssence
            carriesReferencedKeys = isVersionFile && referencesEncryptedEssence
        } else {
            coverage = .allEssence
            nothingToEncrypt = false
            carriesReferencedKeys = false
        }
    }

    /// The one question every surface asks — the export window, the Findings
    /// strip (through the planner), the main window's badges and the
    /// first-export question — so none can disagree with another.
    ///
    /// - Parameters:
    ///   - wantsVersionFile: OV/VF as the naming helper and the export window
    ///     set it. A VF is written only when the project can be one.
    ///   - standard: the export window's standard; nil reads it as the window
    ///     does, off the first composition.
    ///   - writesOwnEssence: the export window's selection; nil reads the
    ///     reels (a subtitle on one, or a silent sound asked for).
    ///   - requested: nil is the project's choice; true asks "what would
    ///     encrypting do", for the first-export question.
    public static func forExport(project: DCPProject,
                                 wantsVersionFile: Bool,
                                 standard: DCPStandard? = nil,
                                 writesOwnEssence: Bool? = nil,
                                 requested: Bool? = nil) -> DCPExportEncryption {
        let first = project.compositions.first
        let source = first?.reels ?? []
        return DCPExportEncryption(
            requested: requested ?? project.packaging.encrypt,
            standard: standard ?? first?.standard ?? project.standard,
            isVersionFile: wantsVersionFile && first != nil && project.canBeVersionFile,
            hasComposition: first != nil,
            writesOwnEssence: writesOwnEssence ?? (project.compositions.contains {
                $0.reels.contains { $0.subtitle != nil }
            } || project.packaging.addSilentAudio),
            referencesEncryptedEssence: source.contains {
                $0.picture?.keyID != nil || $0.sound?.keyID != nil
            })
    }

    /// The project's own choice, for a package of the type the project states.
    public init(project: DCPProject, isVersionFile: Bool? = nil) {
        self = Self.forExport(project: project,
                              wantsVersionFile: isVersionFile ?? (project.packaging.packageType == .vf))
    }

    /// What goes on `DCPPackageWriter.Request.encrypt`.
    public var isEncrypting: Bool { coverage != .none || carriesReferencedKeys }

    /// Nothing new is encrypted, but the key file for the OV's encrypted
    /// track files is written for this VF.
    public var writesOnlyReferencedKeys: Bool { nothingToEncrypt && carriesReferencedKeys }

    /// True when an asset of `kind` placed in the package is encrypted.
    public func covers(_ kind: DCPAssetKind) -> Bool {
        switch coverage {
        case .none:          return false
        case .allEssence:    return true
        case .subtitlesOnly: return kind == .subtitle
        }
    }

    /// The media mode an OV export uses.
    ///
    /// Copy puts the source's track files in the package byte for byte, and
    /// the writer refuses to call that encrypted — so encrypting an OV that
    /// carries existing track files rewraps them. Essence encoded from linked
    /// sources is copied unless it has to be rewrapped; a Bv2.1 profile always
    /// rewraps.
    ///
    /// - Parameter hasSourceMedia: the composition carries picture or sound
    ///   (as a track file or a linked source). Without any there is nothing
    ///   to rewrap, and the chosen mode stands.
    public func mediaMode(chosen: DCPPackageWriter.MediaMode,
                          enforcesBv21: Bool,
                          essenceIsAllLinked: Bool,
                          hasSourceMedia: Bool) -> DCPPackageWriter.MediaMode {
        if enforcesBv21 { return .rewrap }
        if hasSourceMedia && isEncrypting { return .rewrap }
        if essenceIsAllLinked { return .copy }
        return chosen
    }

    /// True when the encryption choice is what takes the Copy/Rewrap choice
    /// away from the operator.
    public func forcesRewrap(hasSourceMedia: Bool) -> Bool {
        hasSourceMedia && isEncrypting
    }

    /// What the export will encrypt, as the main window shows it: the pool
    /// assets (by file path) and the linked or subtitle sources (by id) that
    /// sit on a reel of any composition, for the kinds `coverage` includes.
    /// An asset left in the Assets and placed on no reel is not exported, so
    /// it is not encrypted either.
    public func encryptedItems(in project: DCPProject) -> EncryptedItems {
        var items = EncryptedItems()
        guard isEncrypting else { return items }
        for reel in project.compositions.flatMap(\.reels) {
            for (kind, ref) in [(DCPAssetKind.picture, reel.picture),
                                (.sound, reel.sound),
                                (.subtitle, reel.subtitle)] {
                guard let ref, covers(kind) else { continue }
                if let path = ref.filePath { items.paths.insert(path) }
                if let id = ref.sourceTrackID { items.sourceIDs.insert(id) }
            }
        }
        return items
    }

    public struct EncryptedItems: Equatable, Sendable {
        public var paths: Set<String> = []
        public var sourceIDs: Set<UUID> = []

        public var isEmpty: Bool { paths.isEmpty && sourceIDs.isEmpty }

        public init(paths: Set<String> = [], sourceIDs: Set<UUID> = []) {
            self.paths = paths
            self.sourceIDs = sourceIDs
        }

        public func contains(path: String?) -> Bool {
            path.map(paths.contains) ?? false
        }

        public func contains(sourceID: UUID?) -> Bool {
            sourceID.map(sourceIDs.contains) ?? false
        }

        /// A reel slot: the file it names, or the source it is written from.
        public func contains(_ ref: DCPAssetRef?) -> Bool {
            contains(path: ref?.filePath) || contains(sourceID: ref?.sourceTrackID)
        }
    }
}
