import Foundation

// MARK: - Picture essence: the JPEG 2000 frames themselves
//
// The rules read `PackageContext.pictureFacts`, which exist only when
// `ValidationOptions.j2kScan` asked for them. Without a scan every rule here
// is skipped — reported as not run, never as passed.
//
// One defect on every frame is one finding, with the frame count in the
// detail: an encoder writes the same headers on all 170 000 frames of a
// feature, and 170 000 identical rows would bury the one that matters.

enum PictureRules {
    static var all: [ValidationRule] {
        [
            CodestreamFamily(family: .profile,
                             id: "J2C-PROFILE",
                             name: "JPEG 2000 profile and image geometry (Rsiz, size, components, bit depth)"),
            CodestreamFamily(family: .coding,
                             id: "J2C-CODING",
                             name: "JPEG 2000 coding parameters (wavelet, levels, code-blocks, precincts, quantisation)"),
            CodestreamFamily(family: .structure,
                             id: "J2C-STRUCTURE",
                             name: "JPEG 2000 codestream structure (tile-parts, TLM, POC, markers)"),
            CodestreamFamily(family: .budget,
                             id: "DCI-J2C-MAX-BITRATE",
                             name: "JPEG 2000 frames within the DCI bit-rate ceilings"),
            PictureTracksConsistent(),
            PictureFramesInspected(),
            BitrateAnalysis(),
        ]
    }

    static let profileClause = "ISO/IEC 15444-1 Amd.1; SMPTE ST 429-4"

    /// How many frames, and which, a finding is about.
    static func extent(_ o: PackageContext.PictureFact.Occurrence,
                       of fact: PackageContext.PictureFact) -> String {
        let scope = fact.sampled
            ? "\(o.frames) of the \(fact.framesExamined) frames sampled (of \(fact.frameCount))"
            : (o.frames == fact.framesExamined ? "all \(fact.frameCount) frames" : "\(o.frames) of \(fact.frameCount) frames")
        return "Seen on \(scope); first at frame \(o.firstFrame)."
    }

    /// One rule per issue family, all fed by the same scan.
    struct CodestreamFamily: ValidationRule {
        let family: J2KIssue.Family
        let id: String
        let name: String
        var clause: String { family == .budget ? "DCI DCSS §4.4; SMPTE ST 429-4" : PictureRules.profileClause }
        let scope = RuleScope.essence
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool {
            ctx.pictureFacts.contains { $0.unreadable == nil && $0.framesExamined > 0 }
        }

        func check(_ ctx: PackageContext) -> [Finding] {
            ctx.pictureFacts.flatMap { fact in
                (fact.occurrences + fact.inconsistencies)
                    .filter { $0.issue.family == family }
                    .map { o in
                        Finding(ruleID: "\(id)-\(o.issue.key.uppercased())", clause: clause,
                                severity: o.issue.severity,
                                message: "\(fact.relativePath): \(o.issue.message)",
                                detail: PictureRules.extent(o, of: fact),
                                assetPath: fact.relativePath)
                    }
            }
        }
    }

    /// Every reel's picture must be the same kind of picture: easyDCP's
    /// "Picture tracks in a CPL compatible". A server switches decoder state
    /// at a reel boundary only so far — a 2K reel spliced into a 4K
    /// composition, or a change of wavelet levels, is a playback stop.
    struct PictureTracksConsistent: ValidationRule {
        let id = "J2C-CPL-CONSISTENT"
        let clause = "SMPTE ST 429-2 §8"
        let name = "Picture track files in a composition share profile, size and wavelet levels"
        let scope = RuleScope.cpl
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool {
            ctx.pictureFacts.filter { $0.profile != nil }.count > 1
        }

        func check(_ ctx: PackageContext) -> [Finding] {
            let byID = Dictionary(ctx.pictureFacts.compactMap { f in f.assetID.map { ($0, f) } },
                                  uniquingKeysWith: { a, _ in a })
            var out: [Finding] = []
            for cpl in ctx.cpls {
                let facts = cpl.reels.compactMap { $0.picture?.id }.compactMap { byID[$0] }
                    .filter { $0.profile != nil }
                guard let first = facts.first, facts.count > 1 else { continue }
                func describe(_ f: PackageContext.PictureFact) -> String {
                    "\(f.width)×\(f.height), \(f.profile == .cinema4K ? "4K" : "2K") profile, \(f.levels.map(String.init) ?? "?") levels"
                }
                for f in facts.dropFirst()
                where f.profile != first.profile || f.width != first.width || f.height != first.height
                    || f.levels != first.levels {
                    out.append(Finding(
                        ruleID: id, clause: clause, severity: .error,
                        message: "\(cplName(cpl)): \(f.relativePath) is \(describe(f)) where \(first.relativePath) is \(describe(first)).",
                        detail: "Every reel of a composition must carry the same kind of picture; a server may stop or drop frames at the reel boundary.",
                        assetPath: f.relativePath, cplID: cpl.id))
                }
            }
            return out
        }
    }

    /// A picture track file that could not be opened was NOT checked, and the
    /// report has to say so rather than let the other rules pass on nothing.
    struct PictureFramesInspected: ValidationRule {
        let id = "J2C-NOT-CHECKED"
        let clause = PictureRules.profileClause
        let name = "Every picture track file was inspected"
        let scope = RuleScope.essence
        let severity = Severity.info

        func applies(to ctx: PackageContext) -> Bool { !ctx.pictureFacts.isEmpty }

        func check(_ ctx: PackageContext) -> [Finding] {
            ctx.pictureFacts.compactMap { fact in
                guard let why = fact.unreadable else { return nil }
                let encrypted = why.localizedCaseInsensitiveContains("encrypted")
                return Finding(
                    ruleID: id, clause: clause, severity: encrypted ? .info : .error,
                    message: "\(fact.relativePath): its JPEG 2000 frames were NOT checked.",
                    detail: why + (encrypted ? " Load the key file (.dcpdig) and validate again." : ""),
                    assetPath: fact.relativePath)
            }
        }
    }

    /// The numbers behind the budget rule, reported whether or not anything
    /// is over: easyDCP's "JPEG 2000 Bit Rate" section. An operator deciding
    /// whether to re-encode wants the headroom, not just a pass.
    struct BitrateAnalysis: ValidationRule {
        let id = "J2C-BITRATE"
        let clause = "DCI DCSS §4.4"
        let name = "JPEG 2000 bit rate (average, largest frame)"
        let scope = RuleScope.essence
        let severity = Severity.info

        func applies(to ctx: PackageContext) -> Bool {
            ctx.pictureFacts.contains { $0.framesExamined > 0 }
        }

        func check(_ ctx: PackageContext) -> [Finding] {
            ctx.pictureFacts.filter { $0.framesExamined > 0 }.map { fact in
                let avg = fact.megabitsPerSecond(bytes: fact.averageFrameBytes)
                let peak = fact.megabitsPerSecond(bytes: Double(fact.largestFrameBytes))
                func mbps(_ v: Double?) -> String { v.map { String(format: "%.1f Mb/s", $0) } ?? "—" }
                let limit = fact.frameRate.map { J2KCinemaProfile.maxFrameBytes(fps: $0) }
                let headroom = limit.map { l -> String in
                    let pct = Double(fact.largestFrameBytes) / Double(max(1, l)) * 100
                    return String(format: " — %.0f%% of the %d-byte ceiling", pct, l)
                } ?? ""
                let scope = fact.sampled
                    ? "Over \(fact.framesExamined) sampled frames of \(fact.frameCount); validate with deep analysis to measure every frame."
                    : "Over all \(fact.frameCount) frames."
                return Finding(
                    ruleID: id, clause: clause, severity: .info,
                    message: "\(fact.relativePath): average \(mbps(avg)), largest frame \(fact.largestFrameBytes) bytes (\(mbps(peak))) at frame \(fact.largestFrameIndex)\(headroom).",
                    detail: scope + (fact.frameRate.map { " Measured at \(J2KCinemaProfile.formatRate($0)) fps." } ?? ""),
                    assetPath: fact.relativePath)
            }
        }
    }
}
