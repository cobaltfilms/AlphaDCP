import Foundation

// MARK: - The picture track file's header, one fact per file
//
// The codestream scan (`PictureEssenceScan`) needs the essence, and so a key
// when the package is encrypted. The header does not: an encrypted track
// file's header metadata is in clear. So these facts exist for every picture
// track file the package ships, encrypted or not, and cost one asdcp-info run
// each — a second or less, whatever the file's size.

extension PackageContext {

    public struct PictureDescriptorFact: Sendable, Equatable {
        public var assetID: UUID?
        public var relativePath: String
        /// The CPL slot said stereoscopic (MainStereoscopicPicture).
        public var cplStereoscopic: Bool
        /// The header as printed. Nil when nothing could be read; `unreadable`
        /// says why.
        public var dump: MXFHeaderDump?
        public var unreadable: String?
        /// The first picture essence element's KLV key. For an encrypted file
        /// it comes from the triplet's SourceKey.
        public var essenceElementKey: [UInt8]?
        public var keyFromTriplet: Bool = false

        public init(assetID: UUID?, relativePath: String, cplStereoscopic: Bool = false,
                    dump: MXFHeaderDump? = nil, unreadable: String? = nil,
                    essenceElementKey: [UInt8]? = nil, keyFromTriplet: Bool = false) {
            self.assetID = assetID
            self.relativePath = relativePath
            self.cplStereoscopic = cplStereoscopic
            self.dump = dump
            self.unreadable = unreadable
            self.essenceElementKey = essenceElementKey
            self.keyFromTriplet = keyFromTriplet
        }

        /// Stereoscopic by either witness: the file's own essence type or the
        /// CPL slot it sits in.
        public var isStereoscopic: Bool { dump?.isStereoscopic == true || cplStereoscopic }
    }
}

extension PackageContextBuilder {

    /// Reads the header of every picture track file the package ships.
    /// A VF's picture lives in its OV and contributes nothing here.
    static func extractPictureDescriptorFacts(_ ctx: PackageContext) -> [PackageContext.PictureDescriptorFact] {
        var seen: Set<UUID> = []
        var out: [PackageContext.PictureDescriptorFact] = []
        for cpl in ctx.cpls {
            for (_, asset) in cpl.trackFileAssets where asset.kind.isPicture {
                guard let id = asset.id, seen.insert(id).inserted,
                      let file = ctx.file(for: id) else { continue }
                var fact = PackageContext.PictureDescriptorFact(assetID: id, relativePath: file.relativePath,
                                                 cplStereoscopic: asset.kind == .mainStereoscopicPicture)
                switch PictureHeaderProbe.read(file.url) {
                case .dump(let d): fact.dump = d
                case .failed(let why): fact.unreadable = why
                }
                if let k = EssenceElementKey.first(in: file.url) {
                    fact.essenceElementKey = k.key
                    fact.keyFromTriplet = k.fromTriplet
                }
                out.append(fact)
            }
        }
        return out
    }
}
