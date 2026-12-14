import Foundation

// MARK: - Running the rules
//
// The engine is deliberately dull: build a context, run every rule that
// applies, collect the outcomes. All the judgement lives in the rules, and all
// the tolerance lives in the parsers, which leaves this file with nothing to
// do but ordering and bookkeeping — and that is the point, because it means a
// new rule is a new file and nothing else.

public struct ValidationReport: Sendable {
    public var packageName: String
    public var packageURL: URL
    public var packageKind: PackageKind
    public var isSMPTE: Bool
    public var declaresBv21: Bool
    /// Every rule that ran, plus the ones that were skipped and why.
    public var outcomes: [RuleOutcome]
    /// Parse-stage findings, which belong to no rule.
    public var parseFindings: [Finding]
    public var options: ValidationOptions

    public init(packageName: String, packageURL: URL, packageKind: PackageKind,
                isSMPTE: Bool, declaresBv21: Bool, outcomes: [RuleOutcome],
                parseFindings: [Finding], options: ValidationOptions) {
        self.packageName = packageName
        self.packageURL = packageURL
        self.packageKind = packageKind
        self.isSMPTE = isSMPTE
        self.declaresBv21 = declaresBv21
        self.outcomes = outcomes
        self.parseFindings = parseFindings
        self.options = options
    }

    public var findings: [Finding] {
        parseFindings + outcomes.flatMap(\.findings)
    }

    public func findings(_ severity: Severity) -> [Finding] {
        findings.filter { $0.severity == severity }
    }

    public var errors: [Finding] { findings(.error) }
    public var warnings: [Finding] { findings(.warning) }
    public var notes: [Finding] { findings(.info) }

    public var totalChecks: Int { outcomes.count }
    public var passedChecks: Int { outcomes.filter { $0.status == .pass }.count }
    public var skippedChecks: Int { outcomes.filter { $0.status == .skipped }.count }

    /// Failed on any error, Warning on warnings only, Success otherwise —
    /// the same three-verdict model easyDCP reports, so the two can be
    /// compared package for package.
    public enum Verdict: String, Sendable {
        case success = "Success", warning = "Warning", failed = "Failed"
    }

    public var verdict: Verdict {
        if !errors.isEmpty { return .failed }
        if !warnings.isEmpty { return .warning }
        return .success
    }

    public var summary: String {
        switch verdict {
        case .success:
            return String(localized: "Validation passed — \(passedChecks) of \(totalChecks) checks.")
        case .warning:
            return String(localized: "Validation passed with \(warnings.count) warning(s).")
        case .failed:
            return String(localized: "Validation failed — \(errors.count) error(s).")
        }
    }
}

public enum ValidationEngine {

    /// Validates one already-built context.
    public static func run(_ ctx: PackageContext,
                           rules: [ValidationRule] = RuleRegistry.all) -> ValidationReport {
        var outcomes: [RuleOutcome] = []
        for rule in rules {
            guard !ctx.options.suppressedRules.contains(rule.id) else { continue }
            guard rule.applies(to: ctx) else {
                outcomes.append(RuleOutcome(rule: rule.id, name: rule.name, clause: rule.clause,
                                            scope: rule.scope, status: .skipped, findings: []))
                continue
            }
            let findings = rule.check(ctx)
            let status: RuleOutcome.Status
            if findings.contains(where: { $0.severity == .error }) {
                status = .fail
            } else if findings.contains(where: { $0.severity == .warning }) {
                status = .warn
            } else {
                status = .pass
            }
            outcomes.append(RuleOutcome(rule: rule.id, name: rule.name, clause: rule.clause,
                                        scope: rule.scope, status: status, findings: findings))
        }
        return ValidationReport(
            packageName: ctx.package.name,
            packageURL: ctx.rootURL,
            packageKind: ctx.package.kind,
            isSMPTE: ctx.isSMPTE,
            declaresBv21: ctx.declaresBv21,
            outcomes: outcomes,
            parseFindings: ctx.parseFindings,
            options: ctx.options)
    }

    /// Validates one package folder.
    public static func validate(packageURL: URL,
                                options: ValidationOptions = ValidationOptions()) -> ValidationReport {
        guard let map = PackageDiscovery.assetMapURL(in: packageURL) else {
            // Not a package root. Rather than refuse, say so as a finding —
            // an operator who pointed at the wrong folder needs to be told
            // that, not handed an error dialog with no report behind it.
            let stub = DiscoveredPackage(rootURL: packageURL,
                                         assetMapURL: packageURL.appendingPathComponent("ASSETMAP"),
                                         pklURLs: [], cplURLs: [])
            let finding = Finding(
                ruleID: "PARSE-ASSETMAP",
                clause: "SMPTE ST 429-9",
                severity: .error,
                message: "No ASSETMAP in \(packageURL.lastPathComponent) — this folder is not a DCP.",
                detail: "Select the folder that directly contains ASSETMAP, CPL and PKL files.")
            return run(PackageContext(package: stub, parseFindings: [finding], options: options),
                       rules: [])
        }
        let package = PackageDiscovery.inventory(root: packageURL, assetMapURL: map)
        return run(PackageContextBuilder.build(package, options: options))
    }

    /// Validates every DCP found under a folder — the delivery-drive case.
    public static func validateTree(at url: URL,
                                    options: ValidationOptions = ValidationOptions()) -> [ValidationReport] {
        PackageContextBuilder.build(at: url, options: options).map { run($0) }
    }
}
