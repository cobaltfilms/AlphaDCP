import Foundation
import AlphaSubCore

// MARK: - Timed text: the font has to be able to draw the subtitles
//
// A package can be structurally perfect and still show blank where an accent
// should be. The font travels inside the track file (SMPTE) or beside it
// (InterOp), and nothing in the package's XML says which language it was
// subset for — so a Dutch document carrying the English delivery's font is
// invisible to every structural check, ours included, until a projector or
// easyDCP tries to lay out a glyph that is not there.
//
// That is not hypothetical. A delivered VF failed at the lab with
//
//   Code 35158: One or more characters required by the timed text are missing
//   in the Font file. Missing characters: 'Ë', 'ç', 'ë', 'ï'
//
// after passing QC here. These three rules close that gap, and the third one
// is as important as the other two: an encrypted asset we could not open is
// reported as NOT CHECKED rather than passed, because a validator that stays
// silent about what it could not see is how the first two get trusted.

enum TimedTextRules {
    static var all: [ValidationRule] {
        [
            FontCoversText(),
            FontIsPresent(),
            FontCoverageInspected(),
        ]
    }

    /// SMPTE ST 428-7 §5.6 / ISO 26428-7: every character the document renders
    /// must exist in a font the package carries.
    struct FontCoversText: ValidationRule {
        let id = "ST428-7-FONT-COVERAGE"
        let clause = "SMPTE ST 428-7 §5.6"
        let name = "Embedded fonts cover the subtitle text"
        let scope = RuleScope.timedText
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool {
            ctx.timedTextFontFacts.contains { $0.status == .checked }
        }

        func check(_ ctx: PackageContext) -> [Finding] {
            ctx.timedTextFontFacts.filter { $0.status == .checked && !$0.missing.isEmpty }
                .map { fact in
                    let chars = fact.missing.map { "'\($0)'" }.joined(separator: ", ")
                    let path = fact.relativePath
                    // One complete sentence per key, joined by a space: a
                    // sentence assembled from fragments cannot be translated,
                    // and the optional one in the middle ("First: …") is why
                    // this is not a single key. The count goes in as text so
                    // it is not grouped for the locale.
                    //
                    // `Bilingual` rather than a localized String: the same
                    // finding is read in the app, in its language, and in the
                    // exported QC report, which is in English for whoever
                    // receives it.
                    let occurrences = "\(fact.occurrences)"
                    var sentences = [
                        Bilingual("Missing characters: \(chars)."),
                        Bilingual("\(occurrences) line(s) need them."),
                    ]
                    if let first = fact.firstText {
                        sentences.append(Bilingual("First: “\(first)”."))
                    }
                    sentences.append(Bilingual("The font is a subset that does not include these glyphs — almost always a font cut for a different language."))
                    sentences.append(Bilingual("Re-export the asset with a font that covers this text."))
                    // With and without the language: two sentences, not one
                    // with an optional parenthesis spliced in.
                    let message: Bilingual
                    if let language = fact.language {
                        message = Bilingual("\(path) (\(language)): the font it carries has no glyph for \(chars) — a projector draws nothing in their place.")
                    } else {
                        message = Bilingual("\(path): the font it carries has no glyph for \(chars) — a projector draws nothing in their place.")
                    }
                    let detail = Bilingual.joined(sentences)
                    return Finding(
                        ruleID: id, clause: clause, severity: .error,
                        message: message.localized,
                        detail: detail.localized,
                        englishMessage: message.english,
                        englishDetail: detail.english,
                        assetPath: fact.relativePath,
                        cplID: fact.cplID, reelIndex: fact.reelIndex)
                }
        }
    }

    /// A document that renders text needs a font to render it with, and every
    /// font it names has to be in the package.
    struct FontIsPresent: ValidationRule {
        let id = "ST428-7-FONT-PRESENT"
        let clause = "SMPTE ST 428-7 §5.6"
        let name = "Every declared font is in the package"
        let scope = RuleScope.timedText
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool {
            ctx.timedTextFontFacts.contains { $0.status != .unreadable }
        }

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []
            for fact in ctx.timedTextFontFacts {
                let path = fact.relativePath
                if fact.status == .noFont {
                    let declared = fact.declaredFonts.joined(separator: ", ")
                    let message = Bilingual("\(path) renders text but carries no usable font.")
                    let detail = fact.declaredFonts.isEmpty
                        ? Bilingual("The document declares no LoadFont, so a player has nothing to draw its subtitles with.")
                        : Bilingual("It declares \(declared), none of which resolved to a readable font.")
                    out.append(Finding(
                        ruleID: id, clause: clause, severity: .error,
                        message: message.localized,
                        detail: detail.localized,
                        englishMessage: message.english,
                        englishDetail: detail.english,
                        assetPath: fact.relativePath,
                        cplID: fact.cplID, reelIndex: fact.reelIndex))
                }
                // A resolved-but-incomplete set: some references found, others
                // not. Reported even when the found ones happen to cover the
                // text, because the missing file is a delivery defect and the
                // next version of the document will need it.
                for reference in fact.unresolvedFonts where fact.status != .noFont {
                    let message = Bilingual("\(path) declares the font \(reference), which is not in the package.")
                    out.append(Finding(
                        ruleID: id, clause: clause, severity: .error,
                        message: message.localized,
                        englishMessage: message.english,
                        assetPath: fact.relativePath,
                        cplID: fact.cplID, reelIndex: fact.reelIndex))
                }
            }
            return out
        }
    }

    /// Says out loud which track files could NOT be inspected.
    ///
    /// An encrypted package's timed text cannot be read without its content
    /// key. Passing it silently is the specific failure this whole family
    /// exists to prevent, so the report states it — as a note, since an
    /// encrypted package is not thereby faulty — and names the remedy: load the
    /// key file and validate again.
    struct FontCoverageInspected: ValidationRule {
        let id = "ST428-7-FONT-NOT-CHECKED"
        let clause = "SMPTE ST 428-7 §5.6"
        let name = "Every timed-text track file was inspected"
        let scope = RuleScope.timedText
        let severity = Severity.info

        func applies(to ctx: PackageContext) -> Bool {
            !ctx.timedTextFontFacts.isEmpty
        }

        func check(_ ctx: PackageContext) -> [Finding] {
            ctx.timedTextFontFacts.filter { $0.status == .unreadable }.map { fact in
                let path = fact.relativePath
                let message = Bilingual("\(path) could not be opened, so its font coverage was NOT checked.")
                let detail = Bilingual.joined([
                    Bilingual("The track file is encrypted and no content key for it was loaded."),
                    Bilingual("Load the key file (.dcpdig) and validate again to check the fonts against the text."),
                ])
                return Finding(
                    ruleID: id, clause: clause, severity: .info,
                    message: message.localized,
                    detail: detail.localized,
                    englishMessage: message.english,
                    englishDetail: detail.english,
                    assetPath: fact.relativePath,
                    cplID: fact.cplID, reelIndex: fact.reelIndex)
            }
        }
    }
}
