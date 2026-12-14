import Foundation
import AlphaSubDCPNaming
import AlphaSubDCPRead

// MARK: - Reels as ranges on a timeline
//
// A DCP reel is a contiguous window over the composition: each of its assets
// carries an `entryPoint` into a track file and a `duration`. Every DCP tool
// nonetheless presents reels as a hand-assembled list, which is why building a
// six-reel feature is clerical work.
//
// Treating them as a timeline instead — cut here, merge those, drag that one
// earlier — is just editing the windows. The maths is simple; the danger is
// entirely in what *else* refers to a reel.
//
// ── The thing that makes this risky ─────────────────────────────────────────
//
// Reel INDICES are used as keys elsewhere in the document:
//
//   * `DCPMarkerSet.reelIndex`
//   * `DCPSubtitleSource.Binding.reelLocal(compositionID:reelIndex:)`
//
// Splitting reel 1 shifts every later reel down by one. Do that without
// remapping and a marker placed on the end credits silently moves to the
// previous reel, and a subtitle bound to reel 4 starts rendering on reel 3.
// Neither fails loudly; both produce a wrong package that validates.
//
// So every operation here returns an `IndexMap` alongside the new reels, and
// `DCPProjectStore` is responsible for applying it. This type stays pure so
// the maths can be tested exhaustively; the store owns the consequences.

public enum DCPReelEditing {

    /// How reel indices moved. `nil` means the reel no longer exists as a
    /// distinct reel (it was merged into another).
    public struct IndexMap: Equatable, Sendable {
        public let mapping: [Int: Int?]

        public init(_ mapping: [Int: Int?]) { self.mapping = mapping }

        /// Where old index `i` ended up.
        public func newIndex(for old: Int) -> Int? {
            mapping[old] ?? nil
        }

        /// Identity — for operations that do not disturb ordering.
        public static func identity(count: Int) -> IndexMap {
            IndexMap(Dictionary(uniqueKeysWithValues: (0..<count).map { ($0, Optional($0)) }))
        }
    }

    public struct Outcome: Equatable, Sendable {
        public let reels: [DCPReel]
        public let indexMap: IndexMap
    }

    public enum EditError: Error, Equatable {
        case reelOutOfRange(Int)
        /// The cut fell on a reel boundary, so it would produce a zero-length
        /// reel. Not an error the user can act on — just a no-op.
        case cutOnBoundary
        case needAtLeastTwoReelsToMerge
        case reelsNotConsecutive
        /// The assets do not butt up against each other, so the merged reel
        /// cannot be expressed as one window over one file. Producing it would
        /// require rewrapping essence, which is not what a merge means.
        case assetsNotContiguous(kind: DCPAssetKind, reason: String)
        /// One reel has a track the other lacks. A merged reel cannot have a
        /// picture that stops halfway through.
        case trackMismatch(kind: DCPAssetKind)
    }

    // MARK: Cut

    /// Split the reel containing `compositionOffset` into two.
    ///
    /// Both halves keep the SAME asset UUID: they are two windows over one
    /// track file, not two files. `intrinsicDuration` is likewise unchanged —
    /// it describes the file, not the window.
    ///
    /// RDD 52 §8.2 requires every `Duration` within a reel to be equal, so all
    /// slots are cut at the same local offset. That falls out of doing it this
    /// way rather than needing a separate check.
    public static func cut(_ reels: [DCPReel],
                           atCompositionOffset offset: Int) throws -> Outcome {
        var start = 0
        for (index, reel) in reels.enumerated() {
            let duration = reel.durationEditUnits
            if offset > start && offset < start + duration {
                return try cut(reels, reel: index, atLocalOffset: offset - start)
            }
            // Landing exactly on a boundary would make a zero-length reel.
            if offset == start && index > 0 { throw EditError.cutOnBoundary }
            start += duration
        }
        throw EditError.cutOnBoundary
    }

    /// Split one reel at an offset relative to that reel's own start.
    public static func cut(_ reels: [DCPReel],
                           reel index: Int,
                           atLocalOffset local: Int) throws -> Outcome {
        guard reels.indices.contains(index) else { throw EditError.reelOutOfRange(index) }
        let reel = reels[index]
        guard local > 0, local < reel.durationEditUnits else { throw EditError.cutOnBoundary }

        func head(_ asset: DCPAssetRef?) -> DCPAssetRef? {
            guard var a = asset else { return nil }
            a.duration = local
            return a
        }
        func tail(_ asset: DCPAssetRef?) -> DCPAssetRef? {
            guard var a = asset else { return nil }
            a.entryPoint += local
            a.duration -= local
            return a
        }

        let first = DCPReel(uuid: UUID(),
                            picture: head(reel.picture),
                            sound: head(reel.sound),
                            subtitle: head(reel.subtitle))
        let second = DCPReel(uuid: UUID(),
                             picture: tail(reel.picture),
                             sound: tail(reel.sound),
                             subtitle: tail(reel.subtitle))

        var result = reels
        result.replaceSubrange(index...index, with: [first, second])

        // Everything at or after the cut shifts down by one.
        var mapping: [Int: Int?] = [:]
        for old in reels.indices {
            mapping[old] = old <= index ? old : old + 1
        }
        return Outcome(reels: result, indexMap: IndexMap(mapping))
    }

    // MARK: Merge

    /// Join a consecutive run of reels into one.
    ///
    /// Only legal when each track's windows butt up against each other in the
    /// same file — same asset UUID, and each `entryPoint` exactly where the
    /// previous window ended. Anything else would need essence rewrapped, and
    /// silently producing a reel whose picture jumps is far worse than
    /// refusing.
    public static func merge(_ reels: [DCPReel], indices: [Int]) throws -> Outcome {
        let sorted = indices.sorted()
        guard sorted.count >= 2 else { throw EditError.needAtLeastTwoReelsToMerge }
        guard let first = sorted.first, let last = sorted.last,
              reels.indices.contains(first), reels.indices.contains(last) else {
            throw EditError.reelOutOfRange(sorted.first ?? 0)
        }
        guard sorted == Array(first...last) else { throw EditError.reelsNotConsecutive }

        let run = sorted.map { reels[$0] }

        func merged(_ kind: DCPAssetKind,
                    _ slot: (DCPReel) -> DCPAssetRef?) throws -> DCPAssetRef? {
            let present = run.map(slot)
            if present.allSatisfy({ $0 == nil }) { return nil }
            guard present.allSatisfy({ $0 != nil }) else {
                throw EditError.trackMismatch(kind: kind)
            }
            let assets = present.compactMap { $0 }

            for (previous, next) in zip(assets, assets.dropFirst()) {
                guard previous.uuid == next.uuid else {
                    throw EditError.assetsNotContiguous(
                        kind: kind,
                        reason: "these reels use different \(kind.rawValue) files")
                }
                guard next.entryPoint == previous.entryPoint + previous.duration else {
                    throw EditError.assetsNotContiguous(
                        kind: kind,
                        reason: "there is a gap or overlap between the \(kind.rawValue) segments")
                }
            }

            var result = assets[0]
            result.duration = assets.reduce(0) { $0 + $1.duration }
            return result
        }

        let combined = DCPReel(
            uuid: UUID(),
            picture: try merged(.picture, \.picture),
            sound: try merged(.sound, \.sound),
            subtitle: try merged(.subtitle, \.subtitle))

        var result = reels
        result.replaceSubrange(first...last, with: [combined])

        // Everything in the run collapses onto `first`; later reels shift up.
        let removed = sorted.count - 1
        var mapping: [Int: Int?] = [:]
        for old in reels.indices {
            if old < first {
                mapping[old] = old
            } else if sorted.contains(old) {
                // The first of the run keeps its index; the rest are gone as
                // distinct reels, but their markers and bindings should follow
                // the merged reel rather than vanish.
                mapping[old] = first
            } else {
                mapping[old] = old - removed
            }
        }
        return Outcome(reels: result, indexMap: IndexMap(mapping))
    }

    // MARK: Move

    /// Reorder a reel.
    ///
    /// Structurally always valid: each reel keeps its own windows, so moving
    /// one changes playback order without touching any essence. That is a real
    /// edit — reordering reels of a reference-mode package is exactly how you
    /// build an alternate cut without re-wrapping a single MXF.
    public static func move(_ reels: [DCPReel], from: Int, to: Int) throws -> Outcome {
        guard reels.indices.contains(from) else { throw EditError.reelOutOfRange(from) }
        guard to >= 0, to < reels.count else { throw EditError.reelOutOfRange(to) }
        guard from != to else {
            return Outcome(reels: reels, indexMap: .identity(count: reels.count))
        }

        var result = reels
        let reel = result.remove(at: from)
        result.insert(reel, at: to)

        var mapping: [Int: Int?] = [:]
        for old in reels.indices {
            if old == from {
                mapping[old] = to
            } else if from < to {
                // Everything between shifts one earlier.
                mapping[old] = (old > from && old <= to) ? old - 1 : old
            } else {
                mapping[old] = (old >= to && old < from) ? old + 1 : old
            }
        }
        return Outcome(reels: result, indexMap: IndexMap(mapping))
    }

    // MARK: Adding, removing, duplicating

    /// Append an empty reel.
    ///
    /// Every existing reel keeps its index, so nothing needs remapping — but
    /// this still returns an `Outcome` so the store reconciles through exactly
    /// one path. An operation that "obviously" needs no remap is precisely the
    /// kind that grows one later and gets missed.
    public static func appendEmpty(_ reels: [DCPReel]) -> Outcome {
        Outcome(reels: reels + [DCPReel(uuid: UUID())],
                indexMap: .identity(count: reels.count))
    }

    /// Remove a reel. Everything after it shifts one earlier, and anything
    /// keyed to the removed reel is dropped — `newIndex(for:)` returns nil,
    /// which `remap` turns into a discarded marker set and a subtitle binding
    /// degraded to composition time.
    public static func remove(_ reels: [DCPReel], at index: Int) throws -> Outcome {
        guard reels.indices.contains(index) else { throw EditError.reelOutOfRange(index) }

        var result = reels
        result.remove(at: index)

        var mapping: [Int: Int?] = [:]
        for old in reels.indices {
            if old == index { mapping[old] = Int?.none }
            else if old > index { mapping[old] = old - 1 }
            else { mapping[old] = old }
        }
        return Outcome(reels: result, indexMap: IndexMap(mapping))
    }

    /// Duplicate a reel, inserting the copy directly after the original.
    ///
    /// The copy gets a fresh reel UUID but keeps the *same asset references*,
    /// including their entry points and durations. That is deliberate and is
    /// what makes duplication cheap: both reels point at the same physical
    /// MXFs, so a package with a repeated section needs no extra essence.
    ///
    /// Markers and bindings stay with the ORIGINAL rather than being copied.
    /// A duplicated reel is a new place in the composition; silently cloning
    /// its FFEC into it would invent a marker the user never placed, and
    /// RDD 52 §8.5 counts markers per composition.
    public static func duplicate(_ reels: [DCPReel], at index: Int) throws -> Outcome {
        guard reels.indices.contains(index) else { throw EditError.reelOutOfRange(index) }

        var copy = reels[index]
        copy.uuid = UUID()

        var result = reels
        result.insert(copy, at: index + 1)

        // Everything after the insertion point shifts one later.
        var mapping: [Int: Int?] = [:]
        for old in reels.indices {
            mapping[old] = old <= index ? old : old + 1
        }
        return Outcome(reels: result, indexMap: IndexMap(mapping))
    }

    /// Clear one track slot on a reel.
    ///
    /// Ordering is untouched, so this is an identity remap — but it goes
    /// through `Outcome` for the same reason `appendEmpty` does.
    public static func clear(_ reels: [DCPReel],
                             at index: Int,
                             kind: DCPAssetKind) throws -> Outcome {
        guard reels.indices.contains(index) else { throw EditError.reelOutOfRange(index) }

        var result = reels
        switch kind {
        case .picture:  result[index].picture = nil
        case .sound:    result[index].sound = nil
        case .subtitle: result[index].subtitle = nil
        }
        return Outcome(reels: result, indexMap: .identity(count: reels.count))
    }

    // MARK: Queries

    /// Cumulative start offset of each reel, in edit units.
    public static func boundaries(_ reels: [DCPReel]) -> [Int] {
        var offsets: [Int] = []
        var accumulated = 0
        for reel in reels {
            offsets.append(accumulated)
            accumulated += reel.durationEditUnits
        }
        return offsets
    }

    /// Which reel contains a composition-relative offset.
    public static func reelIndex(_ reels: [DCPReel], atCompositionOffset offset: Int) -> Int? {
        var start = 0
        for (index, reel) in reels.enumerated() {
            let duration = reel.durationEditUnits
            if offset >= start && offset < start + duration { return index }
            start += duration
        }
        return nil
    }

    /// Whether a run of reels could be merged, without performing it — for
    /// enabling a menu item and explaining why it is disabled.
    public static func mergeability(_ reels: [DCPReel], indices: [Int]) -> EditError? {
        do { _ = try merge(reels, indices: indices); return nil }
        catch let error as EditError { return error }
        catch { return nil }
    }
}

// MARK: - Trim

extension DCPReelEditing {

    /// What a trim kept: the new reels, and where each old reel went.
    public struct TrimOutcome: Equatable, Sendable {
        public let reels: [DCPReel]
        /// Old reel index → new index, nil when nothing of it is left.
        public let indexMap: IndexMap
        /// For each surviving old reel, how many of its first frames were cut
        /// off (only ever non-zero on the reel the start cut fell in).
        public let headCut: [Int: Int]
        /// The kept window, in the old composition's edit units.
        public let kept: Range<Int>
    }

    /// Keep only `range` of the composition — what "delete before / after the
    /// playhead" means. A reel the window cuts through keeps its assets as a
    /// narrower window over the same files (the cut's own arithmetic), so a
    /// linked video's leader is simply never read at export: the materializer
    /// writes from each slot's entry point.
    public static func trim(_ reels: [DCPReel], keeping range: Range<Int>) -> TrimOutcome {
        var result: [DCPReel] = []
        var mapping: [Int: Int?] = [:]
        var headCut: [Int: Int] = [:]
        var start = 0
        for (index, reel) in reels.enumerated() {
            let end = start + reel.durationEditUnits
            let lo = max(range.lowerBound, start), hi = min(range.upperBound, end)
            defer { start = end }
            guard lo < hi else { mapping[index] = Int?.none; continue }
            if lo == start && hi == end {
                mapping[index] = result.count
                result.append(reel)
                continue
            }
            let skip = lo - start, length = hi - lo
            func window(_ asset: DCPAssetRef?) -> DCPAssetRef? {
                guard var a = asset else { return nil }
                a.entryPoint += skip
                a.duration = length
                return a
            }
            mapping[index] = result.count
            headCut[index] = skip
            // Markers read from a package ride on the reel itself; keep the
            // ones still inside the window, re-based on its new start.
            let markers = reel.markers?.compactMap { m -> DCPMarker? in
                guard m.offsetEditUnits >= skip, m.offsetEditUnits < skip + length else { return nil }
                var moved = m
                moved.offsetEditUnits -= skip
                return moved
            }
            result.append(DCPReel(uuid: UUID(),
                                  picture: window(reel.picture),
                                  sound: window(reel.sound),
                                  subtitle: window(reel.subtitle),
                                  markers: markers))
        }
        return TrimOutcome(reels: result, indexMap: IndexMap(mapping), headCut: headCut, kept: range)
    }
}
