import Foundation

// MARK: - Composition structure (ST 429-2 §6, ST 429-7)
//
// The rules about how a composition is put together: reels whose tracks agree
// with each other, cuts that lie inside the essence they cut, and a set of
// reels that are homogeneous enough for a server to play without reconfiguring
// mid-show. These are the checks a package fails when it was assembled from
// parts that did not belong together, which is the common failure of a
// hand-built or re-versioned DCP.
//
// Written under the lesson of the FFEC/FFMC false positive: a rule that fires
// on a conformant package is worse than a rule that does not exist, because it
// teaches the operator to stop reading. So every rule here stays silent unless
// the CPL *states* the fact it is judging — a missing element is the business
// of a presence rule, not of a comparison.

enum CompositionRules {
    static var all: [ValidationRule] {
        [
            ReelDurationsAgree(),
            CutsLieInsideTheEssence(),
            EditRatesAreCoherent(),
            PictureCharacteristicsAreCoherent(),
            EveryReelHasPicture(),
            EveryReelHasSound(),
            TimedTextTrackLimits(),
            CompositionsAreUnique(),
        ]
    }

    /// ST 429-7 §6: every track in a reel plays for the same length. A reel
    /// whose sound is four frames longer than its picture is the classic
    /// symptom of an assembly done by hand, and it desyncs everything after it.
    struct ReelDurationsAgree: ValidationRule {
        let id = "ST429-7-REEL-DURATION-EQUAL"
        let clause = "SMPTE ST 429-7 §6"
        let name = "All tracks in a reel have the same duration"
        let scope = RuleScope.reel
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool { !ctx.cpls.isEmpty }

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []
            for cpl in ctx.cpls {
                for (index, reel) in cpl.reels.enumerated() {
                    // Only track files have a timeline length; the marker track
                    // and the metadata asset do not.
                    let durations = reel.assets
                        .filter { $0.kind.isTrackFile }
                        .compactMap { asset -> (String, Int)? in
                            guard let d = asset.effectiveDuration else { return nil }
                            return (asset.kind.rawValue, d)
                        }
                    guard durations.count > 1 else { continue }
                    let lengths = Set(durations.map(\.1))
                    guard lengths.count > 1 else { continue }
                    let detail = durations
                        .map { "\($0.0): \($0.1)" }
                        .joined(separator: "\n")
                    out.append(Finding(
                        ruleID: id, clause: clause, severity: .error,
                        message: "Reel \(index + 1) of \(cplName(cpl)) has tracks of different lengths.",
                        detail: "Every track in a reel must run for the same number of edit units.\n\(detail)",
                        assetPath: cpl.url.lastPathComponent,
                        cplID: cpl.id, reelIndex: index))
                }
            }
            return out
        }
    }

    /// ST 429-7 §6: EntryPoint + Duration must fit within IntrinsicDuration.
    /// A cut that runs past the end of its own track file is a package that
    /// stops mid-reel on a server and plays fine in a lenient player, which is
    /// the worst way to find out.
    struct CutsLieInsideTheEssence: ValidationRule {
        let id = "ST429-7-CUT-BOUNDS"
        let clause = "SMPTE ST 429-7 §6"
        let name = "Every cut lies inside its track file"
        let scope = RuleScope.asset
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool { !ctx.cpls.isEmpty }

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []
            for cpl in ctx.cpls {
                for (reelIndex, asset) in cpl.trackFileAssets {
                    guard let intrinsic = asset.intrinsicDuration else { continue }
                    let entry = asset.entryPoint ?? 0
                    if entry < 0 {
                        out.append(Finding(
                            ruleID: id, clause: clause, severity: .error,
                            message: "Reel \(reelIndex + 1) \(asset.kind.rawValue) has a negative EntryPoint (\(entry)).",
                            assetPath: cpl.url.lastPathComponent,
                            cplID: cpl.id, reelIndex: reelIndex))
                        continue
                    }
                    guard let duration = asset.duration else { continue }
                    guard entry + duration > intrinsic else { continue }
                    out.append(Finding(
                        ruleID: id, clause: clause, severity: .error,
                        message: "Reel \(reelIndex + 1) \(asset.kind.rawValue) is cut past the end of its track file.",
                        detail: "EntryPoint \(entry) + Duration \(duration) = \(entry + duration), but IntrinsicDuration is \(intrinsic).",
                        assetPath: cpl.url.lastPathComponent,
                        cplID: cpl.id, reelIndex: reelIndex))
                }
            }
            return out
        }
    }

    /// ST 429-2 §6: one composition, one edit rate. A server configures its
    /// clock per composition, not per reel.
    ///
    /// Picture and timed text share the composition edit rate; SOUND DOES NOT
    /// and is excluded deliberately — a sound track's EditRate is its audio
    /// sampling rate expressed as a rate (48000 1), and comparing it with 24 1
    /// would fail every conformant DCP ever made.
    struct EditRatesAreCoherent: ValidationRule {
        let id = "ST429-2-EDIT-RATE-COHERENT"
        let clause = "SMPTE ST 429-2 §6"
        let name = "One edit rate across the composition"
        let scope = RuleScope.cpl
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool { !ctx.cpls.isEmpty }

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []
            for cpl in ctx.cpls {
                var seen: [String: [String]] = [:]   // "24 1" → where
                for (reelIndex, asset) in cpl.trackFileAssets {
                    guard asset.kind != .mainSound, let rate = asset.editRate else { continue }
                    let key = "\(rate.num) \(rate.den)"
                    seen[key, default: []].append("reel \(reelIndex + 1) \(asset.kind.rawValue)")
                }
                guard seen.count > 1 else { continue }
                let detail = seen.sorted { $0.key < $1.key }
                    .map { "\($0.key): " + $0.value.joined(separator: ", ") }
                    .joined(separator: "\n")
                out.append(Finding(
                    ruleID: id, clause: clause, severity: .error,
                    message: "\(cplName(cpl)) mixes \(seen.count) different edit rates.",
                    detail: detail,
                    assetPath: cpl.url.lastPathComponent, cplID: cpl.id))
            }
            return out
        }
    }

    /// ST 429-2 §6 homogeneity: a projector cannot change frame rate or aspect
    /// between reels of one composition without a visible reconfiguration.
    ///
    /// Compares only what the CPL states. Reels that omit an attribute are not
    /// compared on it — an omission is a different finding, and inventing a
    /// default here would invent a disagreement with it.
    struct PictureCharacteristicsAreCoherent: ValidationRule {
        let id = "ST429-2-PICTURE-COHERENT"
        let clause = "SMPTE ST 429-2 §6"
        let name = "Picture characteristics match across reels"
        let scope = RuleScope.cpl
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool {
            ctx.cpls.contains { $0.reels.count > 1 }
        }

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []
            for cpl in ctx.cpls where cpl.reels.count > 1 {
                out += disagreement(cpl, "frame rate", \.frameRateRaw)
                out += disagreement(cpl, "screen aspect ratio", \.screenAspectRatio)
            }
            return out
        }

        private func disagreement(_ cpl: ParsedCPL, _ what: String,
                                  _ field: KeyPath<ParsedCPL.TrackAsset, String?>) -> [Finding] {
            var seen: [String: [Int]] = [:]
            for (index, reel) in cpl.reels.enumerated() {
                guard let picture = reel.picture, let value = picture[keyPath: field] else { continue }
                seen[value, default: []].append(index + 1)
            }
            guard seen.count > 1 else { return [] }
            let detail = seen.sorted { $0.key < $1.key }
                .map { "\($0.key): reel(s) \($0.value.map(String.init).joined(separator: ", "))" }
                .joined(separator: "\n")
            return [Finding(
                ruleID: id, clause: clause, severity: .error,
                message: "\(cplName(cpl)) changes \(what) between reels.",
                detail: detail,
                assetPath: cpl.url.lastPathComponent, cplID: cpl.id)]
        }
    }

    /// ST 429-2 §6: every reel carries picture.
    struct EveryReelHasPicture: ValidationRule {
        let id = "ST429-2-REEL-PICTURE"
        let clause = "SMPTE ST 429-2 §6"
        let name = "Every reel has a picture track"
        let scope = RuleScope.reel
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool { !ctx.cpls.isEmpty }

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []
            for cpl in ctx.cpls {
                for (index, reel) in cpl.reels.enumerated() where reel.picture == nil {
                    out.append(Finding(
                        ruleID: id, clause: clause, severity: .error,
                        message: "Reel \(index + 1) of \(cplName(cpl)) has no picture track.",
                        assetPath: cpl.url.lastPathComponent,
                        cplID: cpl.id, reelIndex: index))
                }
            }
            return out
        }
    }

    /// A reel with no sound is legal and occasionally intended, so this warns
    /// rather than fails. Most cinema servers want a sound track on every reel
    /// and a silent-film DCP is normally authored with digital silence, so its
    /// absence is worth saying — just not worth calling non-conformant.
    struct EveryReelHasSound: ValidationRule {
        let id = "ST429-2-REEL-SOUND"
        let clause = "SMPTE ST 429-2 §6"
        let name = "Every reel has a sound track"
        let scope = RuleScope.reel
        let severity = Severity.warning

        func applies(to ctx: PackageContext) -> Bool { !ctx.cpls.isEmpty }

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []
            for cpl in ctx.cpls {
                let silent = cpl.reels.enumerated().filter { $0.element.sound == nil }
                // A composition with no sound anywhere is one decision, stated
                // once. Reel-by-reel it would be a wall of identical findings.
                if silent.count == cpl.reels.count, !cpl.reels.isEmpty {
                    out.append(Finding(
                        ruleID: id, clause: clause, severity: .warning,
                        message: "\(cplName(cpl)) has no sound track at all.",
                        detail: "Legal, but most servers expect one — a silent composition is normally authored with digital silence.",
                        assetPath: cpl.url.lastPathComponent, cplID: cpl.id))
                    continue
                }
                for (index, _) in silent {
                    out.append(Finding(
                        ruleID: id, clause: clause, severity: .warning,
                        message: "Reel \(index + 1) of \(cplName(cpl)) has no sound track, but other reels do.",
                        assetPath: cpl.url.lastPathComponent,
                        cplID: cpl.id, reelIndex: index))
                }
            }
            return out
        }
    }

    /// ST 429-2 §6: at most one on-screen timed-text track per reel, and no
    /// more than seven timed-text tracks in total.
    struct TimedTextTrackLimits: ValidationRule {
        let id = "ST429-2-TT-LIMITS"
        let clause = "SMPTE ST 429-2 §6"
        let name = "Timed-text track counts are within limits"
        let scope = RuleScope.timedText
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool {
            ctx.cpls.contains { cpl in cpl.reels.contains { !$0.timedText.isEmpty } }
        }

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []
            for cpl in ctx.cpls {
                for (index, reel) in cpl.reels.enumerated() {
                    let onScreen = reel.timedText.filter {
                        $0.kind == .mainSubtitle || $0.kind == .mainCaption
                    }
                    if onScreen.count > 1 {
                        out.append(Finding(
                            ruleID: id, clause: clause, severity: .error,
                            message: "Reel \(index + 1) of \(cplName(cpl)) has \(onScreen.count) on-screen timed-text tracks; only one can be displayed.",
                            assetPath: cpl.url.lastPathComponent,
                            cplID: cpl.id, reelIndex: index))
                    }
                    if reel.timedText.count > 7 {
                        out.append(Finding(
                            ruleID: id, clause: clause, severity: .error,
                            message: "Reel \(index + 1) of \(cplName(cpl)) has \(reel.timedText.count) timed-text tracks; the limit is 7.",
                            assetPath: cpl.url.lastPathComponent,
                            cplID: cpl.id, reelIndex: index))
                    }
                }
            }
            return out
        }
    }

    /// ST 429-2 §6: two compositions in one package cannot share an Id.
    /// A repeated CPL id makes "which composition did the KDM authorise?"
    /// unanswerable.
    struct CompositionsAreUnique: ValidationRule {
        let id = "ST429-2-CPL-UNIQUE"
        let clause = "SMPTE ST 429-2 §6"
        let name = "Composition identifiers are unique"
        let scope = RuleScope.package
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool { ctx.cpls.count > 1 }

        func check(_ ctx: PackageContext) -> [Finding] {
            var seen: Set<UUID> = []
            var out: [Finding] = []
            for cpl in ctx.cpls {
                guard let id = cpl.id else { continue }
                if !seen.insert(id).inserted {
                    out.append(Finding(
                        ruleID: self.id, clause: clause, severity: .error,
                        message: "Two compositions in this package share the id \(shortID(id)).",
                        assetPath: cpl.url.lastPathComponent, cplID: id))
                }
            }
            return out
        }
    }
}
