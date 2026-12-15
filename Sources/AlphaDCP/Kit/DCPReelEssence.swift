import Foundation
import AlphaSubDCPRead

// MARK: - What sits in a reel's slot, as the Assets bin knows it
//
// A reel slot records a file path, or the id of a project source (a linked
// video, a linked sound, an authored subtitle). The Bin lists pool assets and
// sources by their own ids and under the operator's names. This is the join:
// the timeline names its clips with it, and hovering or clicking a clip there
// or in the Composition pane finds its row in the Bin.

/// The three essence slots of a reel.
public enum DCPEssenceSlot: CaseIterable, Sendable {
    case picture, sound, subtitle
}

/// One slot's essence: the Bin row it is (nil when it has none — an OV's
/// file, not pooled here) and what to call it.
public struct DCPReelEssence: Equatable, Hashable, Sendable {
    public var binItemID: UUID?
    public var name: String

    public init(binItemID: UUID?, name: String) {
        self.binItemID = binItemID
        self.name = name
    }
}

/// A reel's three slots at once, for a view that draws a whole composition.
public struct DCPReelEssences: Equatable, Hashable, Sendable {
    public var picture: DCPReelEssence?
    public var sound: DCPReelEssence?
    public var subtitle: DCPReelEssence?

    public init(picture: DCPReelEssence? = nil, sound: DCPReelEssence? = nil,
                subtitle: DCPReelEssence? = nil) {
        self.picture = picture
        self.sound = sound
        self.subtitle = subtitle
    }

    public subscript(slot: DCPEssenceSlot) -> DCPReelEssence? {
        switch slot {
        case .picture: return picture
        case .sound: return sound
        case .subtitle: return subtitle
        }
    }
}

public extension DCPProject {

    /// What is in `slot` of `reel`, or nil when the slot is empty or names
    /// nothing this project can describe (an OV-referenced file with no
    /// annotation).
    ///
    /// A source the slot names wins over its file path, as everywhere else:
    /// the path of an authored subtitle is only its eventual output.
    func essence(_ slot: DCPEssenceSlot, of reel: DCPReel) -> DCPReelEssence? {
        let ref: DCPAssetRef?
        switch slot {
        case .picture: ref = reel.picture
        case .sound: ref = reel.sound
        case .subtitle: ref = reel.subtitle
        }
        guard let ref else { return nil }
        if let id = ref.sourceTrackID {
            switch slot {
            case .picture:
                if let source = pictureSources?.first(where: { $0.id == id }) {
                    return DCPReelEssence(binItemID: id, name: source.name)
                }
            case .sound:
                if let source = soundSources?.first(where: { $0.id == id }) {
                    return DCPReelEssence(binItemID: id, name: source.name)
                }
            case .subtitle:
                if let source = subtitleSource(id) {
                    return DCPReelEssence(binItemID: id, name: source.name)
                }
            }
        }
        if let path = ref.filePath {
            let pooled = assetPool.asset(atPath: path)
            return DCPReelEssence(binItemID: pooled?.id, name: assetPool.displayName(forPath: path))
        }
        if let annotation = ref.annotation?.trimmingCharacters(in: .whitespacesAndNewlines),
           !annotation.isEmpty {
            return DCPReelEssence(binItemID: nil, name: annotation)
        }
        return nil
    }

    /// Every slot of `reel`.
    func essences(of reel: DCPReel) -> DCPReelEssences {
        DCPReelEssences(picture: essence(.picture, of: reel), sound: essence(.sound, of: reel),
                        subtitle: essence(.subtitle, of: reel))
    }
}
