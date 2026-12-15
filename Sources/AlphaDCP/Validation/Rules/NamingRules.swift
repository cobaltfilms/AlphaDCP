import Foundation
import AlphaSubDCPNaming

// MARK: - The name against the content (ISDCF DCNC)
//
// The DCNC name is the only part of a package most people ever read. A booth
// picks the reel by it, a lab routes by it, a playlist is built from it — and
// nothing in the package makes it true. It is a claim, and until now nothing
// checked the claim against the contents.
//
// What that costs: an `…_IT-XX_…` package (the field says "no subtitles")
// carrying English subtitles will be scheduled as the undubbed version and go
// on screen without the titles the distributor paid for, or with titles a
// territory contractually cannot show. Neither is visible from the folder name,
// which is the whole problem.
//
// ClairMeta does look at one of these, and files it as a *note* under 265
// checks — true, and easy to never read. These are errors, because a lab is
// entitled to reject a package whose name misdescribes it, and because the
// operator can fix it in seconds if told.
//
// Every rule follows the house lesson from the FFEC/FFMC false positive: fire
// only when the name *states* the field AND the package *states* the
// contradicting fact. A name with no language field, or a CPL that declares
// nothing, produces silence — never a guess.

enum NamingRules {
    static var all: [ValidationRule] {
        [
            SubtitlePresenceMatchesTheName(),
            SubtitleLanguageMatchesTheName(),
            PackageTypeMatchesWhatItShips(),
            VersionNumberMatchesTheName(),
            FrameRateMatchesTheName(),
        ]
    }

    /// The subtitle codes of a CPL's DCNC language field, upper-cased — `["FR"]`
    /// for `EN-FR`, `["FR", "NL"]` for `EN-FR-NL` or `EN-FR+NL`, `["XX"]` for
    /// none — and the subtitle part as the name writes it, for messages. nil
    /// when the name states no language field.
    private static func namedSubtitles(_ cpl: ParsedCPL) -> (display: String, codes: [String])? {
        guard let title = cpl.contentTitleText, !title.isEmpty else { return nil }
        let parsed = ISDCFNameParser.parse(title)
        let codes = parsed.subtitleLanguages.filter { !$0.isEmpty }
        guard !codes.isEmpty else { return nil }
        let display = parsed.subtitleField?.uppercased() ?? codes.joined(separator: "+")
        return (display, codes)
    }

    /// ISDCF: the subtitle half of the language field is `XX` when the
    /// composition carries no subtitles, and the subtitle language when it
    /// does. The two cannot both be true.
    ///
    /// This is the one the reported package failed: exported as `IT-XX` while
    /// carrying an English subtitle track, because the export derived the
    /// language from the *imported* OV's name instead of from the subtitles
    /// assigned to the CPL.
    struct SubtitlePresenceMatchesTheName: ValidationRule {
        let id = "ISDCF-NAME-SUBTITLE-PRESENCE"
        let clause = "ISDCF Digital Cinema Naming Convention"
        let name = "The name's subtitle field matches whether the CPL has subtitles"
        let scope = RuleScope.naming
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool { !ctx.cpls.isEmpty }

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []
            for cpl in ctx.cpls {
                guard let (named, codes) = NamingRules.namedSubtitles(cpl) else { continue }
                let saysNone = codes == ["XX"]
                let subtitles = cpl.reels.flatMap(\.timedText)
                let hasSubtitles = !subtitles.isEmpty

                if saysNone, hasSubtitles {
                    let reels = cpl.reels.enumerated()
                        .filter { !$0.element.timedText.isEmpty }
                        .map { "reel \($0.offset + 1)" }
                        .joined(separator: ", ")
                    out.append(Finding(
                        ruleID: id, clause: clause, severity: .error,
                        message: "The name says “XX” (no subtitles) but this composition carries \(subtitles.count) subtitle asset(s).",
                        detail: "\(cpl.contentTitleText ?? "")\nSubtitles in \(reels). "
                              + "Rename the package to the subtitle language, or remove the subtitles.",
                        cplID: cpl.id))
                } else if !saysNone, !hasSubtitles {
                    out.append(Finding(
                        ruleID: id, clause: clause, severity: .error,
                        message: "The name says the subtitles are “\(named)” but this composition carries none.",
                        detail: "\(cpl.contentTitleText ?? "")\nUse “XX” for a composition with no subtitles.",
                        cplID: cpl.id))
                }
            }
            return out
        }
    }

    /// The base language of a DCNC tag or a BCP-47 tag — "EN" for EN, EUS and
    /// en-US alike.
    ///
    /// The distinction this draws is the whole rule. ISDCF gives almost every
    /// region its own code (en-US is EUS, pt-BR is QBP), so comparing DCNC tags
    /// directly makes a track tagged `en-US` in an `EN`-named package an error
    /// — and `en-US` is what a Mac hands you by default. That is the cry-wolf
    /// failure. A different base language is a real mistake; the same language
    /// in a different region is a precision difference, and they get different
    /// severities.
    private static func baseLanguage(ofDCNC tag: String) -> String {
        let bcp47 = ISDCFLanguageTable.bcp47(forDCNCTag: tag) ?? tag
        return baseLanguage(ofBCP47: bcp47)
    }

    private static func baseLanguage(ofBCP47 tag: String) -> String {
        (tag.split(separator: "-").first.map(String.init) ?? tag).uppercased()
    }

    /// When both the name and the subtitle asset state a language, they have to
    /// be the same language.
    ///
    /// Only checkable because the CPL now carries `<Language>` on its subtitle
    /// assets; while the exporter dropped that element there was nothing to
    /// compare the name against.
    struct SubtitleLanguageMatchesTheName: ValidationRule {
        let id = "ISDCF-NAME-SUBTITLE-LANGUAGE"
        let clause = "ISDCF Digital Cinema Naming Convention"
        let name = "The name's subtitle language matches the subtitle asset's"
        let scope = RuleScope.naming
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool { !ctx.cpls.isEmpty }

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []
            for cpl in ctx.cpls {
                // Compared per code: an asset agrees with the name when it is
                // one of the field's subtitle languages (`EN-FR-NL` names two).
                guard let (named, codes) = NamingRules.namedSubtitles(cpl), codes != ["XX"]
                else { continue }
                for (index, reel) in cpl.reels.enumerated() {
                    for asset in reel.timedText {
                        // Only compare when the asset says something. An
                        // undeclared language is a different finding's business.
                        guard let raw = asset.language, !raw.isEmpty else { continue }
                        let declared = (ISDCFLanguageTable.dcnc(forBCP47: raw)
                                        ?? raw.uppercased())
                        guard !codes.contains(declared) else { continue }

                        let declaredBase = NamingRules.baseLanguage(ofBCP47: raw)
                        let sameBase = codes.contains {
                            NamingRules.baseLanguage(ofDCNC: $0) == declaredBase
                        }
                        if !sameBase {
                            // Wrong language outright — the audience gets
                            // subtitles in a language nobody ordered.
                            out.append(Finding(
                                ruleID: id, clause: clause, severity: .error,
                                message: "The name says the subtitles are “\(named)” but reel \(index + 1)'s subtitle asset declares “\(raw)”.",
                                detail: cpl.contentTitleText,
                                cplID: cpl.id, reelIndex: index))
                        } else {
                            // Same language, different region. Real — European
                            // vs Brazilian Portuguese is a redelivery — but not
                            // an error, because the common case is a track
                            // tagged "en-US" in a package correctly named EN.
                            out.append(Finding(
                                ruleID: id, clause: clause, severity: .recommended,
                                message: "The name says “\(named)” but reel \(index + 1)'s subtitle asset declares “\(raw)” (DCNC “\(declared)”) — the same language, a different region.",
                                detail: (cpl.contentTitleText.map { "\($0)\n" } ?? "")
                                      + "Name it “\(declared)” if the regional variant matters.",
                                cplID: cpl.id, reelIndex: index))
                        }
                    }
                }
            }
            return out
        }
    }

    /// `OV` means the package ships everything its CPLs reference; `VF` means
    /// it deliberately references assets that live in another package. A name
    /// claiming the wrong one sends the package to the wrong shelf: a "VF"
    /// that is really complete gets held waiting for an OV that is not coming,
    /// and an "OV" that is missing its picture fails at ingest.
    struct PackageTypeMatchesWhatItShips: ValidationRule {
        let id = "ISDCF-NAME-PACKAGE-TYPE"
        let clause = "ISDCF Digital Cinema Naming Convention"
        let name = "OV/VF in the name matches whether assets are external"
        let scope = RuleScope.naming
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool {
            !ctx.cpls.isEmpty && ctx.assetMap != nil
        }

        func check(_ ctx: PackageContext) -> [Finding] {
            // Take the package type from the CPL names, which is where the
            // convention puts it. Compositions disagreeing with each other is
            // a different problem; use the first that states one.
            guard let declared = ctx.cpls.lazy.compactMap({ cpl -> String? in
                guard let title = cpl.contentTitleText else { return nil }
                return ISDCFNameParser.parse(title).packageType
            }).first else { return [] }

            // An asset is external when nothing in this package provides it:
            // no ASSETMAP path, or a path with no file behind it.
            var external: [UUID] = []
            for id in ctx.referencedTrackFileIDs {
                guard let path = ctx.assetPathsByID[id] else { external.append(id); continue }
                if ctx.inventory[ctx.normalize(path)] == nil { external.append(id) }
            }

            let title = ctx.cpls.first?.contentTitleText
            if declared == "OV", !external.isEmpty {
                return [Finding(
                    ruleID: id, clause: clause, severity: .error,
                    message: "The name says “OV” but \(external.count) referenced asset(s) are not in this package.",
                    detail: (title.map { "\($0)\n" } ?? "")
                          + "An OV is self-contained. Ship the missing assets, or name it VF.",
                    cplID: ctx.cpls.first?.id)]
            }
            if declared == "VF", external.isEmpty {
                return [Finding(
                    ruleID: id, clause: clause, severity: .error,
                    message: "The name says “VF” but this package ships every asset its CPLs reference.",
                    detail: (title.map { "\($0)\n" } ?? "")
                          + "A self-contained package is an OV.",
                    cplID: ctx.cpls.first?.id)]
            }
            return []
        }
    }
}

// MARK: - The content-type modifiers
//
// `FTR-2-25` is a feature, version 2, at 25 fps — DCNC 9.6 puts Version and
// FrameRate in that field, and both restate something the CPL already says.
//
// ClairMeta checks the frame rate but has no version check at all, so a package
// named `FTR-2` shipping ST 429-16 `<VersionNumber>1</VersionNumber>` passes
// every validator. Two cuts of one feature both declaring version 1 is how a
// booth plays the wrong one, and the number is free to get right.

extension NamingRules {

    /// ST 429-16 `<VersionNumber>` against the name's `FTR-<n>`.
    struct VersionNumberMatchesTheName: ValidationRule {
        let id = "ISDCF-NAME-VERSION-NUMBER"
        let clause = "ISDCF DCNC / SMPTE ST 429-16"
        let name = "The name's version matches the CPL's VersionNumber"
        let scope = RuleScope.naming
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool { !ctx.cpls.isEmpty }

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []
            for cpl in ctx.cpls {
                guard let title = cpl.contentTitleText, !title.isEmpty else { continue }
                let named = ISDCFNameParser.parse(title).versionNumber
                // The 429-16 default is 1, and an absent name modifier means the
                // same, so a CPL that states nothing cannot contradict anything.
                guard let declared = cpl.metadata.versionNumber else { continue }

                if let named, named != declared {
                    out.append(Finding(
                        ruleID: id, clause: clause, severity: .error,
                        message: "The name says version \(named) but the CPL declares VersionNumber \(declared).",
                        detail: "\(title)\nThey are the same fact written twice — correct whichever is wrong.",
                        cplID: cpl.id))
                } else if named == nil, declared > 1 {
                    // The name understates rather than contradicts. Reported
                    // gently: plenty of houses never use the modifier, and DCNC
                    // can only express a single digit anyway.
                    let expressible = declared <= 9
                    out.append(Finding(
                        ruleID: id, clause: clause, severity: .recommended,
                        message: "The CPL declares VersionNumber \(declared) but the name states no version, which reads as version 1.",
                        detail: expressible
                            ? "\(title)\nName it “\(ISDCFNameParser.parse(title).contentType ?? "FTR")-\(declared)” so the two agree."
                            : "\(title)\nDCNC's version modifier is a single digit, so \(declared) cannot be stated in the name.",
                        cplID: cpl.id))
                }
            }
            return out
        }
    }

    /// The name's `FrameRate` modifier against the composition's edit rate.
    /// Mirrors ClairMeta's own check so the native engine says the same thing
    /// when ClairMeta is not installed.
    struct FrameRateMatchesTheName: ValidationRule {
        let id = "ISDCF-NAME-FRAME-RATE"
        let clause = "ISDCF Digital Cinema Naming Convention"
        let name = "The name's frame rate matches the composition's edit rate"
        let scope = RuleScope.naming
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool { !ctx.cpls.isEmpty }

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []
            for cpl in ctx.cpls {
                guard let title = cpl.contentTitleText, !title.isEmpty,
                      let named = ISDCFNameParser.parse(title).frameRate else { continue }
                // Compare against the picture, which is what a projector runs
                // at. Reels disagreeing with each other is another rule's job.
                let rates = Set(cpl.reels.compactMap { reel -> Int? in
                    guard let r = reel.picture?.editRate, r.den > 0 else { return nil }
                    return r.num / r.den
                })
                guard rates.count == 1, let actual = rates.first, actual != named else { continue }
                out.append(Finding(
                    ruleID: id, clause: clause, severity: .error,
                    message: "The name says \(named) fps but the picture runs at \(actual) fps.",
                    detail: title, cplID: cpl.id))
            }
            return out
        }
    }
}
