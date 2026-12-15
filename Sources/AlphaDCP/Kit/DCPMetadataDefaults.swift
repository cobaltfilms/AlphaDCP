import Foundation

// MARK: - The metadata a new project starts with
//
// A facility types the same facility, distributor and territory into every
// project it makes, and a mistyped one is a different string in a CPL that a
// TMS shows to a projectionist. They are set once, in Settings ▸ Metadata, and
// every NEW project starts from them.
//
// They are defaults and nothing more: an imported package keeps what its own
// CPL declares, and a project already open is only touched when the operator
// asks for it ("Fill Empty Fields from Defaults").

public struct DCPMetadataDefaults: Equatable, Sendable {

    public var contentKind: String
    public var chain: String?
    public var distributor: String?
    public var facility: String?
    public var releaseTerritory: String?
    /// The screen luminance the house grades for. 14 fL is the theatrical
    /// reference and what an empty setting means.
    public var luminanceFootLamberts: Double

    public init(contentKind: String = "feature",
                chain: String? = nil,
                distributor: String? = nil,
                facility: String? = nil,
                releaseTerritory: String? = nil,
                luminanceFootLamberts: Double = 14) {
        self.contentKind = contentKind
        self.chain = chain
        self.distributor = distributor
        self.facility = facility
        self.releaseTerritory = releaseTerritory
        self.luminanceFootLamberts = luminanceFootLamberts
    }

    // MARK: Storage

    /// The `UserDefaults` keys, shared with the Settings pane's `@AppStorage`.
    public enum Key {
        public static let contentKind = "dcp.metadataDefaults.contentKind"
        public static let chain = "dcp.metadataDefaults.chain"
        public static let distributor = "dcp.metadataDefaults.distributor"
        public static let facility = "dcp.metadataDefaults.facility"
        public static let releaseTerritory = "dcp.metadataDefaults.releaseTerritory"
        public static let luminance = "dcp.metadataDefaults.luminance"
    }

    public static func load(from defaults: UserDefaults = .standard) -> DCPMetadataDefaults {
        func text(_ key: String) -> String? {
            let value = defaults.string(forKey: key)?.trimmingCharacters(in: .whitespaces)
            return value?.isEmpty == false ? value : nil
        }
        // Stored as text so an empty field is "not set" rather than 0 fL.
        let luminance = text(Key.luminance)
            .flatMap { Double($0.replacingOccurrences(of: ",", with: ".")) }
            .flatMap { $0 > 0 ? $0 : nil }
        return DCPMetadataDefaults(
            contentKind: text(Key.contentKind) ?? "feature",
            chain: text(Key.chain),
            distributor: text(Key.distributor),
            facility: text(Key.facility),
            releaseTerritory: text(Key.releaseTerritory),
            luminanceFootLamberts: luminance ?? 14)
    }

    // MARK: Applying

    /// The metadata a brand-new project starts with: these defaults.
    ///
    /// The sample rate is not seeded (#14): stated, 48000 outranked the sound
    /// track file, so a 96 kHz file in a new project was declared 48000.
    /// Unstated, the CPL takes the file's rate, and 48000 when there is none.
    public func newProjectMetadata() -> DCPCPLMetadata {
        var metadata = DCPCPLMetadata(contentKind: contentKind)
        metadata.chain = chain
        metadata.distributor = distributor
        metadata.facility = facility
        metadata.releaseTerritory = releaseTerritory
        metadata.luminanceFootLamberts = luminanceFootLamberts
        return metadata
    }

    /// `metadata` with every field it leaves empty filled from these defaults.
    /// A field that already says something is never replaced — the content
    /// kind included, which always says something. The sample rate is left
    /// alone: empty, it follows the sound track file.
    public func fillingEmptyFields(of metadata: DCPCPLMetadata) -> DCPCPLMetadata {
        var result = metadata
        if result.chain == nil { result.chain = chain }
        if result.distributor == nil { result.distributor = distributor }
        if result.facility == nil { result.facility = facility }
        if result.releaseTerritory == nil { result.releaseTerritory = releaseTerritory }
        if result.luminanceFootLamberts == nil { result.luminanceFootLamberts = luminanceFootLamberts }
        return result
    }
}
