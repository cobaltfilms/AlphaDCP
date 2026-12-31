import SwiftUI
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPNaming
import AlphaDCPKit

// MARK: - Always-on conformance findings
//
// Three pieces:
//
//   * `DCPFindings` — the aggregator. A pure function of the project: marker
//     rules (`Bv21MarkerRules.validate` per composition) plus the structural
//     warnings of `DCPExportPlanner.plan` run in plan-only mode (it is pure
//     and disk-free, so it doubles as a validator), normalised into one
//     `Finding` type.
//   * `FindingsStrip` — the 28-pt bottom strip, always visible. Severity
//     summary or the conformant seal, the first finding's "clause — message",
//     and a click that toggles the drawer.
//   * `FindingsDrawer` — the sheet-up drawer above the strip, grouped by
//     composition then severity. Clicking a row reports the finding through
//     `onNavigate` so the host can select the offending reel/field.
//
// `FindingsHost` wires them together and owns the ~300 ms debounce: the
// recompute never happens during body evaluation (the way the old
// `ValidationStrip` did) but in a cancelled-and-rescheduled task, so a burst
// of edits costs one validation pass, not one per redraw.
//
// This panel is read-only — it never mutates the store, so the
// `markDirty(); snapshotForUndo(); mutate` discipline does not apply here.

// MARK: - Aggregator

struct DCPFindings {

    /// The normalised finding every check source feeds into. `compositionID`
    /// and `reelIndex` are what make click-to-navigate possible, so sources
    /// that know the offender must carry it.
    struct Finding: Identifiable, Hashable, Sendable {

        enum Severity: String, Hashable, Sendable {
            /// Action-blocking at export.
            case error
            /// Informational, never blocking.
            case warning
            /// Not a fault: what a check could not look at. Listed in the
            /// drawer, never counted, never quoted by the strip.
            case information
        }

        let id: UUID
        let severity: Severity
        /// The RDD 52 clause, or "structural" for package-shape problems, so a
        /// user can check the claim against the standard rather than trust us.
        let clause: String
        let message: String
        let compositionID: UUID?
        let reelIndex: Int?
        /// The subtitle source a content finding belongs to. Set only by the
        /// subtitle conformance pass — a package-shape finding has no source.
        let sourceID: UUID?
        /// 1-based cue numbers, as the operator sees them in AlphaSUB and as
        /// easyDCP numbers its spots. "Cue 19 is too short" is actionable;
        /// "a cue is too short" is not.
        let cueNumbers: [Int]
        /// What to do about it, when the check knows. Shown under the message.
        let fix: String?

        init(severity: Severity, clause: String, message: String,
             compositionID: UUID? = nil, reelIndex: Int? = nil,
             sourceID: UUID? = nil, cueNumbers: [Int] = [], fix: String? = nil) {
            self.id = UUID()
            self.severity = severity
            self.clause = clause
            self.message = message
            self.compositionID = compositionID
            self.reelIndex = reelIndex
            self.sourceID = sourceID
            self.cueNumbers = cueNumbers
            self.fix = fix
        }
    }

    let findings: [Finding]

    var errorCount: Int { findings.filter { $0.severity == .error }.count }
    var warningCount: Int { findings.filter { $0.severity == .warning }.count }
    var isConformant: Bool { errorCount == 0 && warningCount == 0 }

    /// The finding the strip quotes: the first error if there is one, else the
    /// first warning — the thing most worth fixing is always what you see.
    var headline: Finding? {
        findings.first { $0.severity == .error } ?? findings.first { $0.severity == .warning }
    }

    // MARK: Compute

    /// Run every check source against the project and normalise the output.
    ///
    /// Pure: no disk access, no mutation. `tracks` is the in-memory cue
    /// content (`store.allTracks()`), which the planner needs to slice
    /// composition-time sources per reel. `packageName` is the main window's
    /// (`AlphaDCPModel.packageName`); without one, the planner's own reading
    /// of the same rule (`DCPExportPlanner.packageName(of:)`).
    static func compute(project: DCPProject,
                        tracks: [UUID: Track],
                        packageName: String? = nil,
                        exportsVersionFile: Bool? = nil) -> DCPFindings {
        var findings: [Finding] = []

        // 1. RDD 52 (Bv2.1) marker rules, per composition — and ONLY when the
        //    project claims Bv2.1.
        //
        //    RDD 52 is a constraint profile, not the spec. Running its clauses
        //    against an InterOp or plain SMPTE 429 package reports violations
        //    of a specification that package was never built to, which is
        //    worse than reporting nothing: it trains the user to ignore the
        //    findings strip. InterOp does not even have a marker asset, so
        //    "FFOC should be present on every CPL" is advice that cannot be
        //    followed.
        for composition in project.compositions {
            var markerSets: [Int: [DCPMarker]] = [:]
            for set in project.markers where set.compositionID == composition.uuid {
                markerSets[set.reelIndex, default: []].append(contentsOf: set.markers)
            }
            let markerFindings = Bv21MarkerRules.validate(.init(
                compositionID: composition.uuid,
                // Each CPL's own kind: a trailer beside a feature is not a
                // feature missing its FFEC.
                contentKind: project.cplMetadata(for: composition.uuid).contentKind,
                reelDurations: composition.reels.map(\.durationEditUnits),
                markerSets: markerSets,
                enforcesBv21: project.profile.enforcesBv21))
            findings.append(contentsOf: markerFindings.map {
                Finding(severity: $0.severity == .error ? .error : .warning,
                        clause: $0.clause,
                        message: $0.message,
                        compositionID: $0.compositionID,
                        reelIndex: $0.reelIndex)
            })
        }

        // 2. Structural warnings from the export planner, run plan-only. The
        // planner is pure — building the request never touches disk — so its
        // warning list (dangling source references, subtitle gaps, diverging
        // edit rates, binding inconsistencies) doubles as validation.
        let name = packageName ?? DCPExportPlanner.packageName(of: project)
        switch DCPExportPlanner.plan(project: project, tracks: tracks, packageName: name,
                                     exportsVersionFile: exportsVersionFile) {
        case .success(let plan):
            // Errors a validator will raise, known from the project alone —
            // a subtitle running past the end of its reel is the first. They
            // belong here, live, and not only in the export's confirmation:
            // the whole point of this strip is that the fact is available
            // while the cue can still be dragged, rather than after a package
            // has been written and run through QC.
            //
            // Where each one points comes from the planner's own record
            // (`Plan.locations`), never from the sentence: it is translated,
            // so a title in quotes or the word "reel" is not there to find.
            // A refusal is the export's own "no": an error until the project
            // changes, never something to confirm past.
            for refusal in plan.refusals {
                let location = plan.location(of: refusal)
                findings.append(Finding(severity: .error,
                                        clause: "structural",
                                        message: refusal,
                                        compositionID: location.compositionID,
                                        reelIndex: location.reelIndex))
            }
            for blocker in plan.blockers {
                let location = plan.location(of: blocker)
                findings.append(Finding(severity: .error,
                                        clause: "structural",
                                        message: blocker,
                                        compositionID: location.compositionID,
                                        reelIndex: location.reelIndex))
            }
            for warning in plan.warnings {
                // An export-flow note, not a project defect: the export sheet
                // attaches the signer. Everything else is a real finding. The
                // planner says which one it is; matching its English opening
                // let it through in every other language.
                if warning == plan.signingWarning { continue }
                let location = plan.location(of: warning)
                findings.append(Finding(severity: .warning,
                                        clause: "structural",
                                        message: warning,
                                        compositionID: location.compositionID,
                                        reelIndex: location.reelIndex))
            }
        case .failure(let error):
            // A failed plan means the package cannot be built at all.
            switch error {
            case .noCompositions:
                findings.append(Finding(severity: .error,
                                        clause: "structural",
                                        message: String(localized: "The project has no compositions — there is nothing to export.")))
            case .frameRateMismatch(let details):
                // One finding per mismatched slot: each names a reel the
                // operator has to go and fix, and collapsing them into one line
                // would hide how many.
                for detail in details {
                    findings.append(Finding(severity: .error,
                                            clause: "structural",
                                            message: detail))
                }
            case .compositionHasNoReels(let index):
                let composition = project.compositions.indices.contains(index)
                    ? project.compositions[index] : nil
                let title = composition?.title ?? String(localized: "Untitled CPL")
                findings.append(Finding(
                    severity: .error,
                    clause: "structural",
                    message: String(localized: "Composition “\(title)” has no reels — it cannot produce a CPL."),
                    compositionID: composition?.uuid))
            }
        }

        // 3. Subtitle content conformance — the 52-character line, the
        // 15-frame minimum spot and the 2-frame minimum gap, measured on the
        // cues themselves.
        //
        // This is here rather than in the export gate on purpose. easyDCP told
        // us three spots were under 15 frames AFTER the package had been
        // written, hashed and delivered; every fact needed to say so was in
        // the cues at import. Because the strip recomputes on any project
        // change, importing an asset is what triggers it — no import path has
        // to remember to ask.
        for issue in DCPSubtitleConformance.check(project: project, tracks: tracks) {
            let cues = issue.cueNumbers.isEmpty ? "" : " (\(cueLabel(issue.cueNumbers)))"
            let severity: Finding.Severity
            switch issue.severity {
            case .error: severity = .error
            case .warning: severity = .warning
            case .information: severity = .information
            }
            findings.append(Finding(
                severity: severity,
                clause: clause(for: issue.kind),
                message: "\(issue.sourceName): \(issue.title)\(cues)",
                compositionID: issue.compositionID,
                sourceID: issue.sourceID,
                cueNumbers: issue.cueNumbers,
                fix: issue.fix))
        }

        return DCPFindings(findings: findings)
    }

    /// "Cue 19" / "Cues 18, 19, 45" / "Cues 18, 19, 45 +12 more" — the numbers
    /// matter more than the prose, and an unbounded list would swamp the row.
    private static func cueLabel(_ numbers: [Int]) -> String {
        let shown = numbers.prefix(6).map(String.init).joined(separator: ", ")
        let rest = numbers.count - min(numbers.count, 6)
        let word = numbers.count == 1
            ? String(localized: "Cue") : String(localized: "Cues")
        return rest > 0 ? "\(word) \(shown) +\(rest)" : "\(word) \(shown)"
    }

    /// A finding's clause as the interface shows it: a standard's clause as
    /// written ("RDD 52 §7.2.5"), the two words the app uses where there is
    /// none in the operator's language.
    static func displayClause(_ clause: String) -> String {
        switch clause {
        case "structural": return String(localized: "structural")
        case "subtitles": return String(localized: "subtitles")
        default: return clause
        }
    }

    /// The clause badge for a content finding. Spot duration and gap are RDD 52
    /// §7.2.5; the 52-character line is a recommendation (§7.2.7) and says so,
    /// so nobody treats it as normative.
    private static func clause(for kind: String) -> String {
        switch kind {
        case "cueTooShort", "gapTooSmall": return "RDD 52 §7.2.5"
        case "lineTooLong", "tooManyLines": return "RDD 52 §7.2.7"
        case "unsupportedFrameRate": return "RDD 52 §7.1"
        case "truncated": return "subtitles"
        default: return "subtitles"
        }
    }
}

// MARK: - Strip (always visible, 28 pt)

struct FindingsStrip: View {
    let result: DCPFindings
    @Binding var drawerPresented: Bool

    /// Which ruleset the seal is claiming. A green "Bv2.1" on a SMPTE 429
    /// package asserts conformance to a profile that was never checked — the
    /// seal has to name what it actually verified.
    var profile: DCPProfile = .smpteBv21

    /// Drawn between the findings and the chevron, outside their button:
    /// the QC matrix of the package (its own click).
    var accessory: AnyView = AnyView(EmptyView())

    var body: some View {
        HStack(spacing: 12) {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                drawerPresented.toggle()
            }
        } label: {
            HStack(spacing: 12) {
                summary
                    .font(Theme.ui(11.5, weight: .semibold))
                Hairline(axis: .vertical, color: Theme.divider).frame(height: 14)
                if let headline = result.headline {
                    // The clause is quoted so the claim stays checkable
                    // against the standard rather than taken on our word.
                    Text("\(DCPFindings.displayClause(headline.clause)) — \(headline.message)")
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundStyle(Theme.text2)
                } else {
                    Text("No conformance issues.")
                        .foregroundStyle(Theme.text2)
                }
                Spacer(minLength: 8)
            }
            .font(Theme.ui(11.5))
            .padding(.leading, Theme.Metrics.barPadding)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        accessory
        Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                drawerPresented.toggle()
            }
        } label: {
            Image(systemName: drawerPresented ? "chevron.down" : "chevron.up")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Theme.text3)
                .frame(width: 20, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.trailing, Theme.Metrics.barPadding - 4)
        }
        // The console's status bar.
        .background(Theme.statusBar)
    }

    @ViewBuilder
    private var summary: some View {
        if result.errorCount == 0 && result.warningCount == 0 {
            // The conformant seal. Icon + word + colour — never colour alone.
            Label(profile.displayName, systemImage: "checkmark.seal.fill")
                .foregroundStyle(DCPPalette.conformant)
        } else {
            if result.errorCount > 0 {
                Label(result.errorCount == 1 ? "1 error" : "\(result.errorCount) errors",
                      systemImage: "xmark.octagon.fill")
                    .foregroundStyle(DCPPalette.error)
            }
            if result.warningCount > 0 {
                Label(result.warningCount == 1 ? "1 warning" : "\(result.warningCount) warnings",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(DCPPalette.warning)
            }
        }
    }
}

// MARK: - Drawer

struct FindingsDrawer: View {
    let result: DCPFindings
    /// Read-only, for group titles (composition names, in project order).
    let project: DCPProject
    /// Called when a row is clicked; the host selects the offending
    /// reel/composition from the finding's `compositionID`/`reelIndex`.
    var onNavigate: (DCPFindings.Finding) -> Void

    private struct Group: Identifiable {
        let id: String
        let title: String
        let items: [DCPFindings.Finding]
    }

    /// Composition-level groups in project order, errors before warnings
    /// inside each; package-level findings (no composition attached) last.
    private var groups: [Group] {
        var result: [Group] = []
        for composition in project.compositions {
            let items = items(for: composition.uuid)
            guard !items.isEmpty else { continue }
            result.append(Group(id: composition.uuid.uuidString,
                                title: composition.title.isEmpty ? String(localized: "Untitled CPL") : composition.title,
                                items: items))
        }
        let packageLevel = items(for: nil)
        if !packageLevel.isEmpty {
            result.append(Group(id: "package", title: String(localized: "Package"), items: packageLevel))
        }
        return result
    }

    private func items(for compositionID: UUID?) -> [DCPFindings.Finding] {
        result.findings
            .filter { $0.compositionID == compositionID }
            .sorted { lhs, rhs in
                rank(lhs.severity) != rank(rhs.severity)
                    ? rank(lhs.severity) < rank(rhs.severity)
                    : (lhs.reelIndex ?? -1) < (rhs.reelIndex ?? -1)
            }
    }

    /// Errors, then warnings, then information.
    private func rank(_ severity: DCPFindings.Finding.Severity) -> Int {
        switch severity {
        case .error: return 0
        case .warning: return 1
        case .information: return 2
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Hairline()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                    ForEach(groups) { group in
                        Section {
                            ForEach(group.items) { finding in
                                FindingsRow(finding: finding) { onNavigate(finding) }
                            }
                        } header: {
                            Text(group.title)
                                .consoleLabel(10, color: Theme.text2)
                                .lineLimit(1)
                                .padding(.horizontal, Theme.Metrics.barPadding)
                                .frame(height: 22)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background { ConsoleHeaderBackground() }
                        }
                    }
                    if groups.isEmpty {
                        Text("No conformance issues.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding()
                    }
                }
            }
            .frame(minHeight: 80, maxHeight: 220)
        }
        .background(Theme.panel)
    }
}

// MARK: - One finding row

private struct FindingsRow: View {
    let finding: DCPFindings.Finding
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                // Severity: icon + the WORD + colour, per the colour system —
                // colour is never the only signal.
                switch finding.severity {
                case .error:
                    Label("Error", systemImage: "xmark.octagon.fill")
                        .foregroundStyle(DCPPalette.error)
                case .warning:
                    Label("Warning", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(DCPPalette.warning)
                case .information:
                    // The QC's lowest level, drawn as it is there.
                    Label("Information", systemImage: "info.circle")
                        .foregroundStyle(Theme.text3)
                }

                ClauseBadge(clause: finding.clause)

                if let reel = finding.reelIndex {
                    Text("Reel \(reel + 1)")
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(finding.message)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    // The remedy, not just the complaint. Only content findings
                    // carry one today.
                    if let fix = finding.fix, !fix.isEmpty {
                        Text(fix)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 0)
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct ClauseBadge: View {
    let clause: String

    var body: some View {
        Text(verbatim: DCPFindings.displayClause(clause))
            .font(Theme.mono(10, weight: .medium))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Theme.chip, in: RoundedRectangle(cornerRadius: 3))
            .foregroundStyle(Theme.text2)
    }
}

// MARK: - Host (strip + drawer + debounced recompute)

/// Drop-in replacement for the old `ValidationStrip`: owns the findings
/// state, the drawer presentation, and the ~300 ms debounce that keeps
/// validation off the redraw path.
///
/// Recompute triggers on `store.project` AND `store.contentRevision` (the
/// store is not observable; redraws arrive via `model.markDirty()`, and both
/// are values, so `.onChange` fires exactly when a mutation landed).
///
/// Both, because the cues are not in the project. Watching `project` alone
/// meant a subtitle corrected in AlphaSUB — the whole point of the hand-off —
/// updated the store and left the warning on screen: the timings had moved,
/// the project had not.
struct FindingsHost: View {
    let store: DCPProjectStore
    /// The package's name as the main window shows it (`AlphaDCPModel.packageName`).
    var packageName: String?
    /// Wire to the shared selection/navigation (see §6.3): reel findings
    /// select that reel, composition findings select the composition.
    var onNavigate: (DCPFindings.Finding) -> Void
    /// Shown in the status bar before its chevron (the QC matrix).
    var accessory: AnyView = AnyView(EmptyView())
    /// OV/VF as the naming helper holds it: what the export window will
    /// write, so an encryption refusal here is the one the window shows.
    var exportsVersionFile = false

    @State private var result = DCPFindings(findings: [])
    /// Open or closed as it was left, per Mac (`WindowLayoutStore`).
    @State private var drawerPresented = WindowLayoutStore.shared.findingsDrawerOpen
    @State private var recomputeTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            if drawerPresented {
                FindingsDrawer(result: result, project: store.project, onNavigate: onNavigate)
            }
            FindingsStrip(result: result, drawerPresented: $drawerPresented,
                          profile: store.project.profile, accessory: accessory)
        }
        .onAppear { schedule(immediate: true) }
        .onChange(of: store.project) { _, _ in schedule(immediate: false) }
        .onChange(of: store.contentRevision) { _, _ in schedule(immediate: false) }
        .onChange(of: exportsVersionFile) { _, _ in schedule(immediate: false) }
        .onChange(of: packageName) { _, _ in schedule(immediate: false) }
        .onDisappear { recomputeTask?.cancel() }
        .onChange(of: drawerPresented) { _, open in
            WindowLayoutStore.shared.setFindingsDrawerOpen(open)
        }
        .onReceive(NotificationCenter.default.publisher(for: WindowLayoutStore.didReset)) { _ in
            drawerPresented = false
        }
    }

    private func schedule(immediate: Bool) {
        recomputeTask?.cancel()
        // Snapshot inputs now: the store is not Sendable and must not be read
        // from the task. Both are value types, so this is a cheap copy.
        let project = store.project
        let tracks = store.allTracks()
        let exportsVersionFile = exportsVersionFile
        let name = packageName
        recomputeTask = Task { @MainActor in
            if !immediate {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
            }
            result = DCPFindings.compute(project: project, tracks: tracks, packageName: name,
                                         exportsVersionFile: exportsVersionFile)
        }
    }
}
