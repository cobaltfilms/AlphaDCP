import SwiftUI
import AlphaSubDCPRead

// MARK: - The QC matrix in the toolbar
//
// The console's matrix (`.k-qc`), as the prototype had it: one light per
// family of checks — STRUCT, HASH, COMP, PIC, SND, SUB, SIGN, MARK, NAME —
// and the total on the right. It reads the last QC run of the open
// project's DCP (the one it was imported from, or one exported this
// session): green when the family passed, an amber diamond for a warning, a
// red diamond for an error, a hollow ring when nothing of that family was
// checked. Click it for the Quality Control window.

enum DCPQCFamily: String, CaseIterable, Identifiable {
    case structure, integrity, composition, picture, sound, subtitles, signature, markers, naming

    var id: String { rawValue }

    /// The light's label.
    var label: String {
        switch self {
        case .structure: return "STRUCT"
        case .integrity: return "HASH"
        case .composition: return "COMP"
        case .picture: return "PIC"
        case .sound: return "SND"
        case .subtitles: return "SUB"
        case .signature: return "SIGN"
        case .markers: return "MARK"
        case .naming: return "NAME"
        }
    }

    var title: String {
        switch self {
        case .structure: return String(localized: "Structure")
        case .integrity: return String(localized: "Hashes and file integrity")
        case .composition: return String(localized: "Composition")
        case .picture: return String(localized: "Picture")
        case .sound: return String(localized: "Sound")
        case .subtitles: return String(localized: "Subtitles")
        case .signature: return String(localized: "Signatures")
        case .markers: return String(localized: "Markers")
        case .naming: return String(localized: "Naming")
        }
    }

    /// The family a check of the QC report belongs to. Marker checks are
    /// composition checks in the report; the matrix gives them their own light.
    static func of(_ check: DCPValidator.CheckResult) -> DCPQCFamily {
        of(category: check.category, identifier: check.identifier, name: check.name)
    }

    static func of(_ group: DCPValidator.CheckGroup) -> DCPQCFamily {
        of(category: group.category, identifier: group.identifier, name: group.name)
    }

    static func of(category: DCPValidator.Category, identifier: String, name: String) -> DCPQCFamily {
        let text = (identifier + " " + name).lowercased()
        if text.contains("marker") { return .markers }
        switch category {
        case .package: return .structure
        case .packingList: return .integrity
        case .composition, .other: return .composition
        case .naming: return .naming
        case .picture: return .picture
        case .sound, .immersiveAudio: return .sound
        case .timedText: return .subtitles
        case .signature: return .signature
        }
    }
}

struct DCPQCMatrixState: Equatable {
    enum Light: Equatable {
        case notChecked, ok, warning, error
    }

    var lights: [DCPQCFamily: Light] = [:]
    /// Checks that failed, and checks with a warning — as the report and
    /// the Quality Control tab count them (`QCWording`), not their messages:
    /// one check failing on five files is one error.
    var errors = 0
    var warnings = 0
    /// False until a QC report describes the package.
    var hasReport = false

    func light(_ family: DCPQCFamily) -> Light { lights[family] ?? .notChecked }

    init() {}

    init(report: DCPValidator.Report) {
        hasReport = true
        let counts = QCWording.Counts(report: report)
        errors = counts.failed
        warnings = counts.warnings
        for check in report.checks {
            let family = DCPQCFamily.of(check)
            let light: Light
            switch check.status {
            case .fail: light = .error
            case .warn: light = .warning
            case .pass, .note: light = .ok
            case .skipped: continue
            }
            lights[family] = Self.worse(lights[family] ?? .notChecked, light)
        }
    }

    private static func worse(_ a: Light, _ b: Light) -> Light {
        func rank(_ l: Light) -> Int {
            switch l {
            case .error: return 3
            case .warning: return 2
            case .ok: return 1
            case .notChecked: return 0
            }
        }
        return rank(a) >= rank(b) ? a : b
    }
}

struct DCPQCMatrixView: View {
    @ObservedObject var session: DCPQCSession
    @ObservedObject var model: AlphaDCPModel
    @ObservedObject var jobs: DCPJobQueue
    /// The toolbar's form: a dot per family, its name only when it is
    /// flagged (the rest on hover), so the nine lights fit beside a long
    /// package title. The Quality Control tab shows every name.
    var compact = false
    /// True in the status bar: only a run on this project's DCP shows there.
    /// The Quality Control view shows whatever DCP it checked.
    var projectOnly = true
    /// The well's height: 26 in a toolbar, less in the status bar.
    var height: CGFloat = 26
    /// What a click does; nil where the matrix is only a readout.
    var onOpen: (() -> Void)? = nil
    /// The packages of this project: the one it was imported from, and the
    /// ones exported this session.
    private var projectPackages: Set<String> {
        Self.packages(imported: model.importedPackageURL, jobs: jobs.jobs,
                      openProject: model.store?.project.id)
    }

    /// The queue outlives the project: a package another project wrote in
    /// this session is not the open one's, and its verdict is not shown as
    /// if it were.
    static func packages(imported: URL?, jobs: [DCPJobQueue.Job], openProject: UUID?) -> Set<String> {
        var paths: Set<String> = []
        if let imported { paths.insert(imported.standardizedFileURL.path) }
        for job in jobs where job.projectID == nil || job.projectID == openProject {
            for url in [job.outputURL] + job.outputURLs { paths.insert(url.standardizedFileURL.path) }
        }
        return paths
    }

    /// True when the session's run is about this project's DCP.
    private var isAboutThisProject: Bool {
        guard let url = session.packageURL else { return false }
        if !projectOnly { return true }
        return projectPackages.contains(url.standardizedFileURL.path)
    }

    private var state: DCPQCMatrixState {
        guard isAboutThisProject, session.phase == .finished, let report = session.report,
              report.toolError == nil else { return DCPQCMatrixState() }
        return DCPQCMatrixState(report: report)
    }

    var body: some View {
        row(state)
    }

    /// One line, at its own width.
    private func row(_ state: DCPQCMatrixState) -> some View {
        // Every light is a button: it shows that family of the report. The
        // total shows them all.
        HStack(spacing: compact ? 6 : 10) {
            ForEach(DCPQCFamily.allCases) { family in
                lightButton(family, state)
            }
            Button {
                session.focusedFamily = nil
                onOpen?()
            } label: {
                summary(state)
                    .padding(.leading, 10)
                    .frame(maxHeight: .infinity)
                    .overlay(alignment: .leading) { Theme.divider.frame(width: 1, height: 12) }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(helpText(state))
        }
        .padding(.horizontal, 10)
        .frame(height: height)
        .consoleRecessed(fill: Theme.Tokens.matrixWell.color, border: Theme.divider, cornerRadius: 6, shadow: 0.5)
        // Its own width, always: a toolbar item without an intrinsic size
        // can be squeezed to nothing.
        .fixedSize()
    }

    private func lightButton(_ family: DCPQCFamily, _ state: DCPQCMatrixState) -> some View {
        Button {
            session.focusedFamily = session.focusedFamily == family && onOpen == nil ? nil : family
            onOpen?()
        } label: {
            light(family, state.light(family))
                .padding(.horizontal, 2)
                .background(session.focusedFamily == family && state.hasReport
                            ? Theme.text1.opacity(0.10) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 3))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func summary(_ state: DCPQCMatrixState) -> some View {
        Group {
            if session.isRunning, isAboutThisProject {
                Text(verbatim: "QC " + QCProgressView.percent(session.progress.fraction))
                    .foregroundStyle(Theme.text2)
            } else if !state.hasReport {
                Text("Not checked").foregroundStyle(Theme.text3)
            } else if state.errors > 0 {
                Text(verbatim: QCWording.errors(state.errors)).foregroundStyle(DCPPalette.error)
            } else if state.warnings > 0 {
                Text(verbatim: QCWording.warnings(state.warnings)).foregroundStyle(Theme.warning)
            } else {
                Text("QC passed").foregroundStyle(DCPPalette.conformant)
            }
        }
        .font(Theme.ui(10.5, weight: .semibold))
        .tracking(10.5 * 0.05)
        .textCase(.uppercase)
        .lineLimit(1)
        .fixedSize()
    }

    private func light(_ family: DCPQCFamily, _ light: DCPQCMatrixState.Light) -> some View {
        let colour: Color
        switch light {
        case .error: colour = DCPPalette.error
        case .warning: colour = Theme.warning
        case .ok: colour = DCPPalette.conformant
        case .notChecked: colour = Theme.text3
        }
        return HStack(spacing: 4) {
            Group {
                switch light {
                case .error, .warning:
                    RoundedRectangle(cornerRadius: 1).fill(colour).rotationEffect(.degrees(45))
                case .ok:
                    Circle().fill(colour)
                case .notChecked:
                    Circle().strokeBorder(colour, lineWidth: 1.2)
                }
            }
            .frame(width: 6, height: 6)
            .shadow(color: light == .notChecked ? .clear : colour.opacity(0.7), radius: 3)
            if !compact || light == .error || light == .warning {
                Text(verbatim: family.label)
                    .font(Theme.ui(9, weight: .semibold))
                    .tracking(9 * 0.07)
                    .foregroundStyle(light == .error || light == .warning ? colour : Theme.text3)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .frame(maxHeight: .infinity)
        .help(lightHelp(family, light))
    }

    private func lightHelp(_ family: DCPQCFamily, _ light: DCPQCMatrixState.Light) -> String {
        let verdict: String
        switch light {
        case .error: verdict = String(localized: "error")
        case .warning: verdict = String(localized: "warning")
        case .ok: verdict = String(localized: "passed")
        case .notChecked: verdict = String(localized: "not checked")
        }
        return family.title + " — " + verdict
    }

    private func helpText(_ state: DCPQCMatrixState) -> String {
        let name = model.importedPackageURL?.lastPathComponent ?? session.packageURL?.lastPathComponent ?? ""
        return state.hasReport
            ? String(localized: "Quality control of \u{201C}\(name)\u{201D} — show Quality Control")
            : String(localized: "This DCP has not been checked yet — show Quality Control")
    }
}
