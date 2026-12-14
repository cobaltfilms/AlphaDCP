import Foundation

// MARK: - Marker track coherence (ST 429-7 §6, RDD 52 §8.2)
//
// A MainMarkers asset is virtual: no file, no hash, no PKL entry — its
// IntrinsicDuration IS the timeline its marker offsets index into. That makes
// one authoring bug both common and invisible to most validators: writing the
// LFOC offset as the track's IntrinsicDuration instead of the reel duration
// (observed in easyDCP output and rejected by labs). The reel then declares a
// marker track one frame short, and LFOC points past the end of its own track.
//
// Two rules, two distinct defects:
//   * a marker outside its own track is malformed, full stop — error;
//   * a marker track whose virtual duration is not the reel's is incoherent
//     even when every marker happens to fit — error when short (end-of-reel
//     markers fall out), warning when long (harmless but wrong).
//
// The RDD 52 §8.5 label rules (FFOC/FFMC/FFEC/LFOC presence and placement)
// live in AlphaDCPKit's Bv21MarkerRules, not here: those run against the
// project model, while these run against a parsed package on disk.

enum MarkerRules {
    static var all: [ValidationRule] {
        [
            MarkerOffsetsInsideTrack(),
            MarkerTrackSpansReel(),
        ]
    }

    /// Marker offsets are frame indices into the marker track's virtual
    /// timeline, so the legal range is 0…IntrinsicDuration−1. An offset at or
    /// past IntrinsicDuration references a frame the track does not have.
    struct MarkerOffsetsInsideTrack: ValidationRule {
        let id = "ST429-7-MARKER-IN-RANGE"
        let clause = "SMPTE ST 429-7 §6"
        let name = "Every marker lies on its marker track"
        let scope = RuleScope.reel
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool {
            ctx.cpls.contains { cpl in
                cpl.reels.contains { reel in
                    reel.assets.contains { $0.kind == .mainMarkers && !$0.markers.isEmpty }
                }
            }
        }

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []
            for cpl in ctx.cpls {
                for (index, reel) in cpl.reels.enumerated() {
                    // No stated IntrinsicDuration means there is no range to
                    // judge against — a missing element is a schema finding,
                    // not a range one.
                    guard let track = reel.asset(.mainMarkers),
                          let intrinsic = track.intrinsicDuration else { continue }
                    for marker in track.markers where marker.offset < 0 || marker.offset >= intrinsic {
                        out.append(Finding(
                            ruleID: id, clause: clause, severity: .error,
                            message: "\(marker.label) at offset \(marker.offset) on reel \(index + 1) of \(cplName(cpl)) lies outside its marker track.",
                            detail: "Marker offsets are frame indices into the marker track's virtual timeline, so the legal range here is 0…\(max(0, intrinsic - 1)) (IntrinsicDuration \(intrinsic)). The usual cause is an authoring tool that wrote the marker's offset as the track's IntrinsicDuration instead of the reel duration.",
                            assetPath: cpl.url.lastPathComponent,
                            cplID: cpl.id, reelIndex: index))
                    }
                }
            }
            return out
        }
    }

    /// The marker track annotates the whole reel, so its virtual duration
    /// should be the reel's duration. A shorter track ends before the content
    /// it describes (and pushes end-of-reel markers out of range); a longer
    /// one is harmless but still a misstatement. When the package declares
    /// Bv2.1, an explicit Duration that differs from the reel's also violates
    /// RDD 52 §8.2 ("all Duration elements within a reel shall be equal").
    struct MarkerTrackSpansReel: ValidationRule {
        let id = "ST429-7-MARKER-TRACK-SPAN"
        let clause = "SMPTE ST 429-7 §6"
        let name = "Marker track spans the whole reel"
        let scope = RuleScope.reel
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool {
            ctx.cpls.contains { cpl in
                cpl.reels.contains { $0.asset(.mainMarkers) != nil }
            }
        }

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []
            for cpl in ctx.cpls {
                for (index, reel) in cpl.reels.enumerated() {
                    guard let track = reel.asset(.mainMarkers) else { continue }
                    // The reel's length is what its track files state. When
                    // they disagree, ReelDurationsAgree owns that finding; the
                    // picture's length is the reference a projector uses.
                    guard let reelDuration = reel.picture?.effectiveDuration
                            ?? reel.assets.first(where: { $0.kind.isTrackFile })?.effectiveDuration
                    else { continue }

                    if let intrinsic = track.intrinsicDuration, intrinsic != reelDuration {
                        let short = intrinsic < reelDuration
                        out.append(Finding(
                            ruleID: id, clause: clause,
                            severity: short ? .error : .warning,
                            message: short
                                ? "Reel \(index + 1) of \(cplName(cpl)): the marker track's IntrinsicDuration (\(intrinsic)) is shorter than the reel (\(reelDuration))."
                                : "Reel \(index + 1) of \(cplName(cpl)): the marker track's IntrinsicDuration (\(intrinsic)) is longer than the reel (\(reelDuration)).",
                            detail: "The marker track is a virtual asset — its IntrinsicDuration is the timeline its marker offsets index into, and it should equal the reel duration. A track that ends early pushes end-of-reel markers (LFOC) out of range; the classic signature is IntrinsicDuration equal to the LFOC offset.",
                            assetPath: cpl.url.lastPathComponent,
                            cplID: cpl.id, reelIndex: index))
                    }

                    if let duration = track.duration, duration != reelDuration {
                        out.append(Finding(
                            ruleID: id, clause: clause,
                            severity: ctx.declaresBv21 ? .error : .warning,
                            message: "Reel \(index + 1) of \(cplName(cpl)): the marker track's Duration (\(duration)) differs from the reel duration (\(reelDuration)).",
                            detail: ctx.declaresBv21
                                ? "RDD 52 §8.2 requires all Duration elements within a reel to be equal."
                                : "Every asset on a reel plays for the reel's length.",
                            assetPath: cpl.url.lastPathComponent,
                            cplID: cpl.id, reelIndex: index))
                    }
                }
            }
            return out
        }
    }
}
