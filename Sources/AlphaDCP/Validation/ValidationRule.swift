import Foundation

// MARK: - The rule model
//
// The native DCP validation engine. Everything a rule needs arrives as an
// already-parsed `PackageContext`; a rule is a pure function of that context
// and returns findings. Two consequences, both deliberate:
//
//   * A rule never touches the filesystem, so every rule is unit-testable
//     against a synthetic context with no package on disk.
//   * A rule never throws. A package that cannot be parsed is not an
//     exception, it is a *finding* — produced once by the parsing stage — and
//     the rules whose inputs are missing simply stay silent. This is the
//     "free poetry" requirement: a validator's whole job is to say useful
//     things about a broken package, so dying on one is the one outcome that
//     is never acceptable.

/// How badly a rule was violated.
///
/// Ordered from worst to least: `error` < `warning` < `info` < `recommended`
/// in `Comparable` terms means "sorts first", which is the order a report
/// reads in. Mirrors easyDCP's four severity buckets so reports are
/// comparable check-for-check.
public enum Severity: String, Sendable, Codable, CaseIterable, Comparable {
    /// The standard says "shall". The package is non-conformant and a cinema
    /// server or a lab is entitled to reject it.
    case error
    /// The standard says "should", or the fact is legal but suspicious.
    case warning
    /// Reported for the record — no judgement.
    case info
    /// Best practice beyond any standard (house style, ISDCF guidance).
    case recommended

    private var rank: Int {
        switch self {
        case .error: return 0
        case .warning: return 1
        case .info: return 2
        case .recommended: return 3
        }
    }

    public static func < (a: Severity, b: Severity) -> Bool { a.rank < b.rank }
}

/// What part of the package a rule looks at. Used to group the report tree and
/// to skip whole rule families cheaply (a package with no timed text need not
/// run the timed-text rules).
public enum RuleScope: String, Sendable, Codable, CaseIterable {
    case package, assetMap, pkl, cpl, reel, asset, timedText, essence, naming
}

/// One thing that is wrong (or noteworthy) about a package.
///
/// The locator fields are all optional because they are all genuinely
/// optional: "the ASSETMAP is not well-formed XML" has no CPL and no reel,
/// while "spot 412 in reel 3 of the EN-FR CPL is 11 frames long" has all of
/// them. The report renderer shows whichever are present.
public struct Finding: Sendable, Identifiable, Equatable {
    public let id: UUID
    /// Stable machine identity, e.g. `RDD52-8.5-FFEC`, `ST429-8-HASH`.
    /// Used to merge native findings with ClairMeta's and to suppress rules.
    public let ruleID: String
    /// The clause a human can look up, e.g. `SMPTE RDD 52 §8.5`. Empty when
    /// the finding is structural rather than a spec violation.
    public let clause: String
    public let severity: Severity
    /// One sentence, in the user's terms.
    public let message: String
    /// Optional evidence: computed vs expected hash, the offending XML line,
    /// the full asset list. Shown folded in the report.
    public let detail: String?
    /// The same two in English, when `message` and `detail` are translated.
    ///
    /// A finding is read twice: on screen in the interface language, and in
    /// the exported QC report, which is an English document whatever the app
    /// runs in. nil means the text is English already.
    public let englishMessage: String?
    public let englishDetail: String?

    // Locators.
    public let assetPath: String?
    public let cplID: UUID?
    public let reelIndex: Int?
    public let spotNumber: Int?

    public init(id: UUID = UUID(),
                ruleID: String,
                clause: String = "",
                severity: Severity,
                message: String,
                detail: String? = nil,
                englishMessage: String? = nil,
                englishDetail: String? = nil,
                assetPath: String? = nil,
                cplID: UUID? = nil,
                reelIndex: Int? = nil,
                spotNumber: Int? = nil) {
        self.id = id
        self.ruleID = ruleID
        self.clause = clause
        self.severity = severity
        self.message = message
        self.detail = detail
        self.englishMessage = englishMessage
        self.englishDetail = englishDetail
        self.assetPath = assetPath
        self.cplID = cplID
        self.reelIndex = reelIndex
        self.spotNumber = spotNumber
    }

    /// Equality ignores `id` — two findings describing the same defect are the
    /// same finding, which is what dedup between the native engine and
    /// ClairMeta needs.
    public static func == (a: Finding, b: Finding) -> Bool {
        a.ruleID == b.ruleID && a.severity == b.severity && a.message == b.message
            && a.assetPath == b.assetPath && a.cplID == b.cplID
            && a.reelIndex == b.reelIndex && a.spotNumber == b.spotNumber
    }
}

/// A single conformance rule.
///
/// `check` returns an empty array for "passed" AND for "did not apply". The
/// distinction matters in a report (easyDCP prints skipped checks explicitly),
/// so a rule that deliberately did not run says so via `applies(to:)` instead
/// of by returning nothing.
public protocol ValidationRule: Sendable {
    var id: String { get }
    var clause: String { get }
    /// Human-readable name, shown as the check row in the report.
    var name: String { get }
    var scope: RuleScope { get }
    /// The severity findings will normally carry. A rule may still emit a
    /// different severity per finding (e.g. missing vs merely odd).
    var severity: Severity { get }

    /// False when the rule has nothing to say about this package — an InterOp
    /// package measured against an RDD 52 clause, a package with no subtitles
    /// measured against a timed-text rule. Those become "skipped" rows rather
    /// than silent passes.
    func applies(to ctx: PackageContext) -> Bool
    func check(_ ctx: PackageContext) -> [Finding]
}

public extension ValidationRule {
    func applies(to ctx: PackageContext) -> Bool { true }
}

/// The outcome of running one rule, which is what the report is built from.
public struct RuleOutcome: Sendable, Identifiable {
    public enum Status: String, Sendable { case pass, warn, fail, skipped }

    public var id: String { rule }
    public let rule: String
    public let name: String
    public let clause: String
    public let scope: RuleScope
    public let status: Status
    public let findings: [Finding]

    public init(rule: String, name: String, clause: String, scope: RuleScope,
                status: Status, findings: [Finding]) {
        self.rule = rule
        self.name = name
        self.clause = clause
        self.scope = scope
        self.status = status
        self.findings = findings
    }
}

/// Every rule the engine knows, in report order.
///
/// Rules register themselves here rather than being wired at the call site so
/// that adding a rule is a one-line change and so the report's section tree is
/// derived from the registry, not maintained in parallel with it.
public enum RuleRegistry {
    /// All rules, grouped by scope in the order sections appear in a report.
    public static var all: [ValidationRule] {
        parsing + integrity + signatures + composition + sound + picture + timedText + markers + naming
    }

    /// Rules that report on the parse stage itself (structure before content).
    static var parsing: [ValidationRule] { StructureRules.all }

    /// ST 429-8 / 429-9 asset integrity: presence, size, hash.
    static var integrity: [ValidationRule] { IntegrityRules.all }

    /// ST 429-7/-8 XML signatures and ST 430-2 signer certificates: what a
    /// server verifies before it ingests the package.
    public static var signatures: [ValidationRule] { SignatureRules.all }

    /// ST 429-2 / 429-7 composition structure: reels, cuts, coherence.
    static var composition: [ValidationRule] { CompositionRules.all }

    /// ST 429-2 Annex A / 429-16 audio: what the CPL says about the mix,
    /// checked against the sound track file that carries it.
    static var sound: [ValidationRule] { SoundRules.all }

    /// ISO 15444-1 Amd.1 / ST 429-4 picture essence: every JPEG 2000 frame
    /// read is checked against the cinema profile and the DCI bit budget.
    public static var picture: [ValidationRule] { PictureRules.all + PictureDescriptorRules.all }

    /// ST 428-7 timed text: the fonts a package carries, against the text they
    /// have to draw. Structural checks cannot see a missing glyph.
    public static var timedText: [ValidationRule] { TimedTextRules.all }

    /// ST 429-7 marker-track coherence: offsets in range, virtual duration.
    static var markers: [ValidationRule] { MarkerRules.all }

    /// ISDCF DCNC: the name checked against what the package actually holds.
    /// The `.naming` scope existed here before any rule used it — the family
    /// was planned and never written, so a misnamed package passed silently.
    static var naming: [ValidationRule] { NamingRules.all }
}
