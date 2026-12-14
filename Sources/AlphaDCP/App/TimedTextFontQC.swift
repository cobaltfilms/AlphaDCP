import Foundation
import AlphaDCPValidation
import AlphaSubDCPRead

// MARK: - Glyph coverage, folded into the QC the operator actually runs
//
// ClairMeta checks structure, schemas, hashes and naming. It does not open a
// subtitle document and ask whether the font shipped with it contains the
// letters that document uses — no structural validator does, because nothing
// in a package's XML records which language a font was subset for.
//
// So a package could pass QC here and fail at the lab on
// "One or more characters required by the timed text are missing in the Font
// file". Our own engine now checks it (ST428-7-FONT-*), and this is what puts
// that check in front of the operator: the QC button runs both engines and
// reports one verdict.

enum TimedTextFontQC {

    struct Outcome {
        /// One row per rule: the ones that ran, with what they found, and the
        /// ones that had nothing to look at in this package.
        var checks: [DCPValidator.CheckResult] = []

        var isEmpty: Bool { checks.isEmpty }
    }

    /// The whole QC of one package: ClairMeta and our own engine, as one
    /// report with one verdict.
    ///
    /// Glyph coverage, the picture frames against the cinema profile, the
    /// signatures as a server verifies them: none of those is ClairMeta's, and
    /// each runs off the main actor beside it. They are merged even when
    /// ClairMeta itself could not run — "the validator is not installed" is no
    /// reason to withhold a defect we did find.
    ///
    /// - Parameters:
    ///   - deep: read the essence in full (every picture frame, the content of
    ///     every subtitle track file) rather than its structure and a sample.
    ///   - contentKeys: keys the session holds, so an encrypted package's
    ///     subtitles and picture are inspected rather than reported unchecked.
    static func report(packageURL: URL, deep: Bool, contentKeys: [Data]) async -> DCPValidator.Report {
        do {
            return try await checked(packageURL: packageURL, deep: deep, contentKeys: contentKeys)
        } catch {
            return DCPValidator.Report(packageName: packageURL.lastPathComponent,
                                       toolError: String(localized: "The QC was cancelled."),
                                       toolFailed: true, deepAnalysisRan: deep)
        }
    }

    /// `report`, reporting each stage to `progress` as it goes, and stopping
    /// every engine (ClairMeta's process included) when the calling task is
    /// cancelled, which throws `CancellationError`.
    static func checked(packageURL: URL, deep: Bool, contentKeys: [Data],
                        progress: QCProgressSink? = nil) async throws -> DCPValidator.Report {
        let fontsTask = Task.detached { () -> Outcome in
            progress?.setStage(.fonts, .running)
            defer { progress?.setStage(.fonts, Task.isCancelled ? .waiting : .done) }
            return run(packageURL: packageURL, contentKeys: contentKeys)
        }
        let pictureTask = Task.detached { () -> Outcome in
            progress?.setStage(.picture, .running)
            defer { progress?.setStage(.picture, Task.isCancelled ? .waiting : .done) }
            let reporter = progress.map { sink in
                PictureScanProgress { file, index, count, frame, frames in
                    sink.picture(file: file, index: index, count: count, frame: frame, frames: frames)
                }
            }
            return PictureScanProgress.$current.withValue(reporter) {
                runPicture(packageURL: packageURL, contentKeys: contentKeys, deep: deep)
            }
        }
        let signaturesTask = Task.detached { () -> Outcome in
            progress?.setStage(.signatures, .running)
            defer { progress?.setStage(.signatures, Task.isCancelled ? .waiting : .done) }
            return runSignatures(packageURL: packageURL)
        }
        let natives = [fontsTask, pictureTask, signaturesTask]

        return try await withTaskCancellationHandler {
            let clairMeta: DCPValidator.Report
            progress?.setStage(.clairMeta, .running)
            do {
                clairMeta = try await DCPValidator.validate(
                    packageURL: packageURL, deepAnalysis: deep,
                    progress: progress.map { sink in { sink.clairMeta($0) } })
                progress?.setStage(.clairMeta, .done)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                progress?.setStage(.clairMeta, .done)
                clairMeta = DCPValidator.Report(packageName: packageURL.lastPathComponent,
                                                toolError: error.localizedDescription,
                                                toolFailed: true, deepAnalysisRan: deep)
            }
            let fonts = await fontsTask.value
            let picture = await pictureTask.value
            let signatures = await signaturesTask.value
            try Task.checkCancellation()
            return clairMeta.merging(fonts).merging(picture).merging(signatures)
        } onCancel: {
            natives.forEach { $0.cancel() }
        }
    }

    /// Runs the timed-text font rules over a package.
    ///
    /// - Parameter contentKeys: keys the session holds, so an encrypted
    ///   package's subtitles are inspected rather than skipped. Without them
    ///   the report says the asset was NOT checked — never that it passed.
    ///
    /// Structural only otherwise: no hashing, no sound descriptors. On a
    /// package with no subtitles it reads nothing at all.
    static func run(packageURL: URL, contentKeys: [Data]) -> Outcome {
        let options = ValidationOptions(hashPolicy: .none,
                                        inspectTimedTextEssence: true,
                                        inspectSoundEssence: false,
                                        contentKeys: contentKeys,
                                        inspectPictureDescriptor: false)
        return run(packageURL: packageURL, options: options, rules: RuleRegistry.timedText,
                   category: .timedText)
    }

    /// The picture checks: the MXF header of each picture track file
    /// (operational pattern, wrapping, descriptor — no key needed), and the
    /// JPEG 2000 codestreams themselves against the DCI cinema profile and bit
    /// budget. ClairMeta does neither; easyDCP does both, and a package that
    /// fails there must fail here first.
    ///
    /// - Parameter deep: every frame (a full read of the picture) rather than
    ///   ten per track file. Tied to the panel's deep-analysis box, which
    ///   already means "read the essence, take the time".
    static func runPicture(packageURL: URL, contentKeys: [Data], deep: Bool) -> Outcome {
        let options = ValidationOptions(hashPolicy: .none,
                                        inspectTimedTextEssence: false,
                                        inspectSoundEssence: false,
                                        contentKeys: contentKeys,
                                        j2kScan: deep ? .all : .standardProbe)
        return run(packageURL: packageURL, options: options, rules: RuleRegistry.picture,
                   category: .picture)
    }

    /// The XML signatures of the CPLs and PKLs and the signer certificate
    /// chains, verified natively (ST 429-7/-8, ST 430-2). XML only — no
    /// essence is read, so this costs nothing next to the rest of QC.
    static func runSignatures(packageURL: URL) -> Outcome {
        run(packageURL: packageURL, options: .quick, rules: RuleRegistry.signatures,
            category: .signature)
    }

    private static func run(packageURL: URL, options: ValidationOptions,
                            rules: [ValidationRule],
                            category: DCPValidator.Category) -> Outcome {
        let contexts = PackageContextBuilder.build(at: packageURL, options: options)
        guard let ctx = contexts.first(where: { $0.rootURL == packageURL })
                ?? contexts.first else { return Outcome() }
        let report = ValidationEngine.run(ctx, rules: rules)
        return Outcome(checks: checks(from: report.outcomes, category: category))
    }

    /// The engine's outcomes as rows of the QC report.
    ///
    /// The row's status is not carried over: the report reads it off the
    /// messages, the same way for both engines, so a rule and its findings
    /// cannot tell two stories. A rule that did not apply — a package with no
    /// subtitles — becomes a row marked as such: it is not a check that
    /// passed, and counting it as one would overstate what was verified.
    static func checks(from outcomes: [RuleOutcome],
                       category: DCPValidator.Category) -> [DCPValidator.CheckResult] {
        outcomes.map { row in
            DCPValidator.CheckResult(
                name: row.name,
                identifier: row.rule,
                category: category,
                reference: row.clause,
                source: .native,
                messages: row.findings.map { finding in
                    let level: DCPValidator.Level
                    switch finding.severity {
                    case .error: level = .error
                    case .warning: level = .warning
                    // "For the record" and "best practice" are both notes:
                    // neither is a reservation about the package.
                    case .info, .recommended: level = .note
                    }
                    return .init(
                        level: level,
                        text: [finding.message, finding.detail]
                            .compactMap { $0 }.joined(separator: " "),
                        // The exported report is in English; these are the
                        // same sentences before translation.
                        reportText: [finding.englishMessage ?? finding.message,
                                     finding.englishDetail ?? finding.detail]
                            .compactMap { $0 }.joined(separator: " "))
                },
                skipped: row.status == .skipped)
        }
    }
}

extension DCPValidator.Report {
    /// Folds a native pass into a ClairMeta report so there is one verdict, one
    /// findings list and one exported HTML — rather than two QC answers the
    /// operator has to reconcile.
    ///
    /// Only the checks are added. The verdict, the counts and the lists of
    /// findings are read off them, so the AND of the two engines — a package
    /// ClairMeta likes and whose subtitles cannot be drawn is not a valid
    /// package — needs no bookkeeping here.
    func merging(_ outcome: TimedTextFontQC.Outcome) -> DCPValidator.Report {
        guard !outcome.isEmpty else { return self }
        var merged = self
        merged.checks += outcome.checks
        return merged
    }
}
