import Foundation
import AlphaSubDCPRead

// MARK: - What the QC views say, in words and numbers
//
// One place for every count the Quality Control tab, its window, the status
// bar's strip and the export panel write, so they say the same thing in the
// same words. A count is of CHECKS, as the report counts them: one check that
// failed on five files is one error (its five messages are listed under it),
// never "5 errors" in one place and "1 failed" in another.
//
// Plurals: a separate key for one, so every language gets its singular
// ("1 avertissement", "5 erreurs"); the number is passed as a string, as the
// rest of the catalog does.
//
// Pure, so the rules are tested without a window.

enum QCWording {

    /// How many checks ended how, read from a report's rows.
    struct Counts: Equatable {
        var failed = 0
        var warnings = 0
        /// Passed outright or with a note: a note is for the record.
        var passed = 0
        var skipped = 0

        init(failed: Int = 0, warnings: Int = 0, passed: Int = 0, skipped: Int = 0) {
            self.failed = failed
            self.warnings = warnings
            self.passed = passed
            self.skipped = skipped
        }

        init(_ groups: [DCPValidator.CheckGroup]) {
            for group in groups {
                switch group.status {
                case .fail: failed += 1
                case .warn: warnings += 1
                case .pass, .note: passed += 1
                case .skipped: skipped += 1
                }
            }
        }

        init(report: DCPValidator.Report) {
            self.init(report.groups)
        }

        var isEmpty: Bool { failed + warnings + passed + skipped == 0 }
    }

    // MARK: Counts as words

    // None has words of its own: French says "0 erreur", English "0 errors";
    // "Aucune erreur" / "No errors" is right in every language.

    static func errors(_ count: Int) -> String {
        switch count {
        case 0: return String(localized: "No errors")
        case 1: return String(localized: "1 error")
        default: return String(localized: "\(String(count)) errors")
        }
    }

    static func warnings(_ count: Int) -> String {
        switch count {
        case 0: return String(localized: "No warnings")
        case 1: return String(localized: "1 warning")
        default: return String(localized: "\(String(count)) warnings")
        }
    }

    static func passed(_ count: Int) -> String {
        switch count {
        case 0: return String(localized: "None passed")
        case 1: return String(localized: "1 passed")
        default: return String(localized: "\(String(count)) passed")
        }
    }

    /// A check's status in a word, for VoiceOver.
    static func status(_ status: DCPValidator.CheckResult.Status) -> String {
        switch status {
        case .fail: return String(localized: "Failed")
        case .warn: return String(localized: "Warning")
        case .note: return String(localized: "Note")
        case .pass: return String(localized: "Passed")
        case .skipped: return String(localized: "Did not apply")
        }
    }

    static func didNotApply(_ count: Int) -> String {
        count == 1 ? String(localized: "1 did not apply") : String(localized: "\(String(count)) did not apply")
    }

    // MARK: A family's result column

    /// What a family's row says at its right, the same thing in the same
    /// place for every family: the failures when there are any, else the
    /// warnings, else what passed.
    enum Result: Equatable {
        case notChecked
        case errors(Int)
        case warnings(Int)
        case passed(Int)
        case didNotApply(Int)

        init(_ counts: Counts) {
            if counts.isEmpty { self = .notChecked }
            else if counts.failed > 0 { self = .errors(counts.failed) }
            else if counts.warnings > 0 { self = .warnings(counts.warnings) }
            else if counts.passed > 0 { self = .passed(counts.passed) }
            else { self = .didNotApply(counts.skipped) }
        }

        /// The words: "2 errors", "16 passed", "not checked".
        var text: String {
            switch self {
            case .notChecked: return String(localized: "not checked")
            case .errors(let n): return QCWording.errors(n)
            case .warnings(let n): return QCWording.warnings(n)
            case .passed(let n): return QCWording.passed(n)
            case .didNotApply(let n): return QCWording.didNotApply(n)
            }
        }

        /// The number alone, for a narrow column ("—" when nothing ran).
        var number: String {
            switch self {
            case .notChecked: return "\u{2014}"
            case .errors(let n), .warnings(let n), .passed(let n), .didNotApply(let n): return String(n)
            }
        }
    }

    /// A family's whole tally, for its tooltip: "1 error · 3 passed".
    static func tally(_ counts: Counts) -> String {
        guard !counts.isEmpty else { return String(localized: "not checked") }
        var parts: [String] = []
        if counts.failed > 0 { parts.append(errors(counts.failed)) }
        if counts.warnings > 0 { parts.append(warnings(counts.warnings)) }
        if counts.passed > 0 { parts.append(passed(counts.passed)) }
        if counts.skipped > 0 { parts.append(didNotApply(counts.skipped)) }
        return parts.joined(separator: " · ")
    }

    // MARK: Messages

    /// Whether a message names a file or a path: such a message stays on one
    /// line, the name truncated in its middle.
    static func namesAFile(_ text: String) -> Bool { fileName(in: text) != nil }

    /// A message cut around the first file name or path it holds: the words
    /// before it, the name, the words after it.
    static func fileName(in text: String) -> (before: String, name: String, after: String)? {
        let trim = CharacterSet(charactersIn: "()[]{}\"'“”‘’,;:.")
        var index = text.startIndex
        while index < text.endIndex {
            guard let start = text[index...].firstIndex(where: { !$0.isWhitespace }) else { return nil }
            let end = text[start...].firstIndex(where: \.isWhitespace) ?? text.endIndex
            let token = text[start..<end]
            let word = token.trimmingCharacters(in: trim)
            if !word.isEmpty, isFileName(word), let range = token.range(of: word) {
                return (String(text[..<range.lowerBound]), word, String(text[range.upperBound...]))
            }
            index = end
        }
        return nil
    }

    private static func isFileName(_ word: String) -> Bool {
        if word.contains("/") || word.count > 28 { return true }
        guard let dot = word.lastIndex(of: "."), dot != word.startIndex else { return false }
        return fileExtensions.contains(word[word.index(after: dot)...].lowercased())
    }

    private static let fileExtensions: Set<String> = [
        "mxf", "xml", "ttf", "otf", "woff", "png", "wav", "j2c", "j2k", "tif", "tiff",
        "dcpdig", "html", "pdf", "kdm", "pem", "crt",
    ]

    // MARK: The verdict

    /// The verdict in a few words, beside its mark.
    static func verdict(_ report: DCPValidator.Report) -> String {
        if report.toolFailed { return String(localized: "Incomplete") }
        let counts = Counts(report: report)
        if counts.failed > 0 { return String(localized: "Failed") }
        if counts.warnings > 0 { return String(localized: "Passed with warnings") }
        return String(localized: "Passed")
    }

    /// The verdict as a sentence, counting checks: "QC found 1 error.",
    /// "QC passed with 2 warnings." A tool that could not run says so.
    static func sentence(_ report: DCPValidator.Report) -> String {
        if let toolError = report.toolError { return toolError }
        let counts = Counts(report: report)
        if counts.failed > 0 {
            return counts.failed == 1 ? String(localized: "QC found 1 error.")
                : String(localized: "QC found \(String(counts.failed)) errors.")
        }
        if counts.warnings > 0 {
            return counts.warnings == 1 ? String(localized: "QC passed with 1 warning.")
                : String(localized: "QC passed with \(String(counts.warnings)) warnings.")
        }
        return report.info.isEmpty
            ? String(localized: "QC passed — DCP is valid.")
            : String(localized: "QC passed with notes.")
    }
}
