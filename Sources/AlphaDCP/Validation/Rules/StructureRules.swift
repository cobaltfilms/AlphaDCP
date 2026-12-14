import Foundation

// MARK: - Does this look like a DCP at all?
//
// The rules that run before anything else, because every later rule assumes
// their subject exists. They are also the rules that carry the most weight for
// the "tell me something useful about this broken package" case: an operator
// handed a folder that will not play needs to know it has no PKL far more than
// they need a hash check.

enum StructureRules {
    static var all: [ValidationRule] {
        [
            HasPackingList(),
            HasComposition(),
            CompositionHasReel(),
            ReelSlotsRecognised(),
            AssetMapCoversPKL(),
            PKLCoversReferencedAssets(),
            IdentifiersAreURNUUIDs(),
            AssetIDsAreUnique(),
            IssueDatesAreUTC(),
        ]
    }

    /// ST 429-9: the ASSETMAP marks exactly the packing lists it ships, and a
    /// package without one cannot be ingested.
    struct HasPackingList: ValidationRule {
        let id = "ST429-9-PKL-PRESENT"
        let clause = "SMPTE ST 429-9"
        let name = "Package contains a packing list"
        let scope = RuleScope.package
        let severity = Severity.error

        func check(_ ctx: PackageContext) -> [Finding] {
            guard ctx.pkls.isEmpty else { return [] }
            // Distinguish "no PKL file" from "the PKL is there but unreadable":
            // the parse stage already reported the latter, and claiming the
            // package has no packing list when it has an unreadable one would
            // be both a second finding for one defect and a false statement.
            guard ctx.package.pklURLs.isEmpty, ctx.package.unreadableXML.isEmpty else { return [] }
            return [Finding(
                ruleID: id, clause: clause, severity: .error,
                message: "The package contains no packing list (PKL).",
                detail: "ST 429-9 requires the ASSETMAP to reference at least one PKL, and the PKL is what carries the asset hashes and sizes. Without it the package cannot be verified or ingested.")]
        }
    }

    /// ST 429-2: a DCP with no composition has nothing to play.
    struct HasComposition: ValidationRule {
        let id = "ST429-2-CPL-PRESENT"
        let clause = "SMPTE ST 429-2 §6"
        let name = "Package contains a composition"
        let scope = RuleScope.package
        let severity = Severity.error

        func check(_ ctx: PackageContext) -> [Finding] {
            guard ctx.cpls.isEmpty, ctx.package.cplURLs.isEmpty,
                  ctx.package.unreadableXML.isEmpty else { return [] }
            return [Finding(
                ruleID: id, clause: clause, severity: .error,
                message: "The package contains no composition playlist (CPL).")]
        }
    }

    /// ST 429-7: a CPL shall carry at least one reel.
    struct CompositionHasReel: ValidationRule {
        let id = "ST429-7-REEL-PRESENT"
        let clause = "SMPTE ST 429-7 §6"
        let name = "Composition contains at least one reel"
        let scope = RuleScope.cpl
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool { !ctx.cpls.isEmpty }

        func check(_ ctx: PackageContext) -> [Finding] {
            ctx.cpls.filter { $0.reels.isEmpty }.map { cpl in
                Finding(ruleID: id, clause: clause, severity: .error,
                        message: "\(cplName(cpl)) has no reels.",
                        assetPath: cpl.url.lastPathComponent, cplID: cpl.id)
            }
        }
    }

    /// A reel slot we do not recognise is reported rather than ignored.
    ///
    /// Deliberately a *warning*, not an error: ST 429-7's AssetList is
    /// extensible and a private track is legal. But a validator that silently
    /// dropped a slot would report "this reel has picture and sound" about a
    /// reel that also carries something nobody in the chain understands, and
    /// that silence is how a package reaches a projector with a surprise in
    /// it.
    struct ReelSlotsRecognised: ValidationRule {
        let id = "STRUCT-REEL-SLOT-UNKNOWN"
        let clause = "SMPTE ST 429-7 §6"
        let name = "Reel track types are recognised"
        let scope = RuleScope.reel
        let severity = Severity.warning

        func applies(to ctx: PackageContext) -> Bool { !ctx.cpls.isEmpty }

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []
            for cpl in ctx.cpls {
                for (index, reel) in cpl.reels.enumerated() {
                    for asset in reel.assets where asset.kind == .other {
                        out.append(Finding(
                            ruleID: id, clause: clause, severity: .warning,
                            message: "Reel \(index + 1) of \(cplName(cpl)) carries a track type this validator does not recognise.",
                            detail: "The slot was left unchecked. Private track types are legal, but nothing downstream is obliged to understand them.",
                            assetPath: cpl.url.lastPathComponent,
                            cplID: cpl.id, reelIndex: index))
                    }
                }
            }
            return out
        }
    }

    /// ST 429-9 §6: every asset in the PKL is placed by the ASSETMAP. An asset
    /// the PKL promises but the map does not locate cannot be found by an
    /// ingest station, however present the file is on disk.
    struct AssetMapCoversPKL: ValidationRule {
        let id = "ST429-9-AM-COVERS-PKL"
        let clause = "SMPTE ST 429-9 §6"
        let name = "Every packing-list asset is placed by the ASSETMAP"
        let scope = RuleScope.assetMap
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool { ctx.assetMap != nil && !ctx.pkls.isEmpty }

        func check(_ ctx: PackageContext) -> [Finding] {
            let placed = Set(ctx.assetPathsByID.keys)
            var out: [Finding] = []
            for pkl in ctx.pkls {
                for asset in pkl.assets {
                    guard let assetID = asset.id else { continue }
                    guard !placed.contains(assetID) else { continue }
                    out.append(Finding(
                        ruleID: id, clause: clause, severity: .error,
                        message: "Asset \(shortID(assetID)) is listed in \(pkl.url.lastPathComponent) but the ASSETMAP does not give it a path.",
                        detail: asset.annotationText.map { "Annotation: \($0)" },
                        assetPath: asset.originalFileName ?? asset.annotationText))
                }
            }
            return out
        }
    }

    /// Every track file a CPL references is either in the PKL (an OV) or
    /// deliberately absent (a VF). The severity therefore depends on the
    /// package kind — reporting a VF's missing assets as errors would fail
    /// every VF ever made, which is how a validator gets switched off.
    struct PKLCoversReferencedAssets: ValidationRule {
        let id = "ST429-8-PKL-COVERS-CPL"
        let clause = "SMPTE ST 429-8 §5"
        let name = "Every referenced track file is in the packing list"
        let scope = RuleScope.pkl
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool { !ctx.cpls.isEmpty && !ctx.pkls.isEmpty }

        func check(_ ctx: PackageContext) -> [Finding] {
            let known = Set(ctx.pklAssetsByID.keys)
            let isVF = ctx.package.kind == .vf
            var out: [Finding] = []
            for cpl in ctx.cpls {
                for (reelIndex, asset) in cpl.trackFileAssets {
                    guard let assetID = asset.id, !known.contains(assetID) else { continue }
                    out.append(Finding(
                        ruleID: id, clause: clause,
                        severity: isVF ? .info : .error,
                        message: isVF
                            ? "Reel \(reelIndex + 1) \(asset.kind.rawValue) is supplied by the OV, not this package."
                            : "Reel \(reelIndex + 1) \(asset.kind.rawValue) (\(shortID(assetID))) is referenced by \(cplName(cpl)) but is not in any packing list.",
                        detail: isVF
                            ? "This is normal for a Version File. The composition can only be played alongside the Original Version that ships this asset."
                            : nil,
                        assetPath: cpl.url.lastPathComponent,
                        cplID: cpl.id, reelIndex: reelIndex))
                }
            }
            return out
        }
    }

    /// ST 429-7 §5 / 429-8 §5: identifiers are `urn:uuid:` URNs. A bare UUID
    /// parses fine here and plays fine on most servers, which is exactly why
    /// it survives all the way to a lab that rejects it.
    struct IdentifiersAreURNUUIDs: ValidationRule {
        let id = "ST429-URN-UUID-FORM"
        let clause = "SMPTE ST 429-7 §5, RFC 4122"
        let name = "Identifiers are urn:uuid URNs"
        let scope = RuleScope.package
        let severity = Severity.warning

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []
            func inspect(_ raw: String?, _ what: String, _ file: String, _ cplID: UUID?) {
                guard let raw else { return }
                guard !raw.lowercased().hasPrefix("urn:uuid:") else { return }
                out.append(Finding(
                    ruleID: id, clause: clause, severity: .warning,
                    message: "\(what) is written as \"\(raw)\" rather than a urn:uuid URN.",
                    assetPath: file, cplID: cplID))
            }
            for cpl in ctx.cpls {
                inspect(cpl.rawID, "The composition Id", cpl.url.lastPathComponent, cpl.id)
                for (_, asset) in cpl.trackFileAssets {
                    inspect(asset.rawID, "A \(asset.kind.rawValue) asset Id",
                            cpl.url.lastPathComponent, cpl.id)
                }
            }
            for asset in ctx.assetMap?.assets ?? [] {
                inspect(asset.rawID, "An ASSETMAP asset Id",
                        ctx.package.assetMapURL.lastPathComponent, nil)
            }
            return out
        }
    }

    /// ST 429-2 §6: the set of assets in a package is unique. A repeated id
    /// makes "which file is this?" unanswerable — the failure mode is a server
    /// picking whichever it indexed last.
    struct AssetIDsAreUnique: ValidationRule {
        let id = "ST429-2-ASSET-ID-UNIQUE"
        let clause = "SMPTE ST 429-2 §6"
        let name = "Asset identifiers are unique"
        let scope = RuleScope.package
        let severity = Severity.error

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []

            var seenInMap: Set<UUID> = []
            for asset in ctx.assetMap?.assets ?? [] {
                guard let assetID = asset.id else { continue }
                if !seenInMap.insert(assetID).inserted {
                    out.append(Finding(
                        ruleID: id, clause: clause, severity: .error,
                        message: "Asset \(shortID(assetID)) appears more than once in the ASSETMAP.",
                        assetPath: ctx.package.assetMapURL.lastPathComponent))
                }
            }
            for pkl in ctx.pkls {
                var seen: Set<UUID> = []
                for asset in pkl.assets {
                    guard let assetID = asset.id else { continue }
                    if !seen.insert(assetID).inserted {
                        out.append(Finding(
                            ruleID: id, clause: clause, severity: .error,
                            message: "Asset \(shortID(assetID)) appears more than once in \(pkl.url.lastPathComponent).",
                            assetPath: pkl.url.lastPathComponent))
                    }
                }
            }
            return out
        }
    }

    /// IssueDate is `xs:dateTime`, so every zone spelling is schema-valid and
    /// this rule is purely about what the chain downstream can read. Two real
    /// rejections bracket the answer, and they point in opposite directions:
    ///
    ///   * A lab rejected a package for a numeric offset (`+02:00`) in
    ///     CPL/PKL/ASSETMAP — it wanted the instant expressed in UTC. Older
    ///     cinema servers mis-parse the offset too, with subtitles that never
    ///     display as the known symptom. Still a `.warning`.
    ///   * A cinema server rejected our subtitle XML for the `Z` designator:
    ///     `strptime("%z")` on older libc, and Python's `%z` before 3.7, both
    ///     want a numeric zone and refuse `Z`. Reported as `.info`, not a
    ///     warning — `Z` is legal and common in third-party packages, so
    ///     warning on it would drown the report in noise.
    ///
    /// `+00:00` satisfies both at once and is therefore clean: the value *is*
    /// UTC, and the zone is numeric. It is what we write everywhere (see
    /// `DCPIssueDate`) and what asdcplib and OpenDCP emit.
    ///
    /// Deliberately silent about the naive form (no zone designator at all):
    /// some validators *require* it, so flagging it would whipsaw the operator
    /// between contradictory tools.
    ///
    /// No SMPTE clause: RDD 52 does not constrain IssueDate at all, and the
    /// underlying standards only type it. This is an interoperability finding,
    /// hence the soft severities and an honest empty clause.
    struct IssueDatesAreUTC: ValidationRule {
        let id = "ST429-ISSUE-DATE-UTC"
        let clause = ""
        let name = "IssueDates are written in UTC"
        let scope = RuleScope.package
        let severity = Severity.warning

        func applies(to ctx: PackageContext) -> Bool {
            ctx.assetMap?.issueDate != nil
                || ctx.pkls.contains { $0.issueDate != nil }
                || ctx.cpls.contains { $0.issueDate != nil }
                || ctx.timedTextFacts.contains { $0.issueDate != nil }
        }

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []
            func inspect(_ value: String?, _ what: String, _ file: String, _ cplID: UUID?) {
                guard let value else { return }
                if let offset = Self.numericOffset(value) {
                    out.append(Finding(
                        ruleID: id, clause: clause, severity: .warning,
                        message: "The IssueDate of \(what) carries a numeric timezone offset (\(offset)) instead of UTC.",
                        detail: "\"\(value)\" is valid xs:dateTime, but older cinema servers and several lab validators mis-parse or reject a non-UTC offset — the classic symptom is subtitles that never display. Write the instant in UTC with a numeric zone, e.g. \"2026-08-04T14:39:20+00:00\".",
                        assetPath: file, cplID: cplID))
                } else if Self.usesZDesignator(value) {
                    out.append(Finding(
                        ruleID: id, clause: clause, severity: .info,
                        message: "The IssueDate of \(what) uses the Z designator rather than a numeric +00:00 zone.",
                        detail: "\"\(value)\" is valid xs:dateTime and widely accepted, but some cinema servers parse the zone with strptime(\"%z\") and reject Z outright. \"\(Self.zToNumericOffset(value))\" is the same instant in the spelling every parser reads.",
                        assetPath: file, cplID: cplID))
                }
            }
            if let map = ctx.assetMap {
                inspect(map.issueDate, "the ASSETMAP",
                        ctx.package.assetMapURL.lastPathComponent, nil)
            }
            for pkl in ctx.pkls {
                inspect(pkl.issueDate, pkl.url.lastPathComponent,
                        pkl.url.lastPathComponent, nil)
            }
            for cpl in ctx.cpls {
                inspect(cpl.issueDate, cplName(cpl),
                        cpl.url.lastPathComponent, cpl.id)
            }
            for fact in ctx.timedTextFacts {
                inspect(fact.issueDate, "the wrapped subtitle XML",
                        fact.relativePath, nil)
            }
            return out
        }

        /// The trailing `+HH:MM` / `-HHMM` zone offset of an xs:dateTime, if it
        /// carries one that moves the clock. `Z`, the naive form, and a zero
        /// offset all return nil — a zero offset *is* UTC, which is the whole
        /// point of the rule, so flagging it would contradict the name.
        static func numericOffset(_ value: String) -> String? {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let m = trimmed.range(of: #"[+-]\d{2}:?\d{2}$"#,
                                        options: .regularExpression) else { return nil }
            let offset = String(trimmed[m])
            let digits = offset.filter(\.isNumber)
            return digits.allSatisfy { $0 == "0" } ? nil : offset
        }

        /// True for a value whose zone is spelled with the `Z` designator.
        static func usesZDesignator(_ value: String) -> Bool {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.hasSuffix("Z") || trimmed.hasSuffix("z")
        }

        /// The same instant with `Z` rewritten as `+00:00`, for the suggestion
        /// in the finding.
        static func zToNumericOffset(_ value: String) -> String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard usesZDesignator(trimmed) else { return trimmed }
            return String(trimmed.dropLast()) + "+00:00"
        }
    }
}

// MARK: - Shared naming helpers

/// How a CPL is named in a finding: its content title if it has one (that is
/// what the operator sees in every other tool), else its filename.
func cplName(_ cpl: ParsedCPL) -> String {
    if let title = cpl.contentTitleText, !title.isEmpty { return title }
    return cpl.url.lastPathComponent
}

/// UUIDs are unreadable in prose; the first group is enough to correlate a
/// finding with a filename and short enough to read aloud on the phone.
func shortID(_ id: UUID) -> String {
    String(id.uuidString.prefix(8).lowercased())
}
