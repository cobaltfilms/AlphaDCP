import SwiftUI
import AppKit
import AlphaSubDCPRead

// MARK: - The Quality Control table
//
// One design at two widths: the navigator's Quality Control tab (220 pt and
// up) and Window ▸ Quality Control (560 pt and up) draw the same groups and
// rows; only the result column and the check titles adapt to the width.
//
// Everything sits on one grid, measured from the box's left edge:
//
//   inset 8 · chevron 10 · 5 · mark 12 · 5 · code 40 · 5 · name … · 5 · result · inset 8
//
// A family row is one line, 24 pt high. A check row is indented one step: its
// mark sits in the family code's column and its title starts after it. A
// check that passed is one line too: title, then its reference in a column of
// its own (in the title's tooltip in the narrow column). A check that failed
// or warned has the reference and source on a secondary line under its title,
// then its messages, a row each, aligned with the title. Rows are separated by
// hairlines, in boxes drawn as the inspector's groups are.

enum QCGrid {
    static let inset: CGFloat = 8
    static let chevron: CGFloat = 10
    static let mark: CGFloat = 12
    static let gap: CGFloat = 5
    static let code: CGFloat = 40
    /// A family's row: one line, whatever it says.
    static let familyHeight: CGFloat = 24
    /// The result column: words when the table is wide, the number alone
    /// (the words on hover) in the navigator's narrow column.
    static let resultWide: CGFloat = 108
    static let resultNarrow: CGFloat = 30
    /// Under this width the table is "narrow".
    static let narrowBelow: CGFloat = 330
    /// Where a check's mark sits: under the family's code.
    static let checkIndent: CGFloat = chevron + gap + mark + gap
    /// Where a check's title, and its messages, start.
    static let titleColumn: CGFloat = checkIndent + mark + gap
    /// The summary's label column.
    static let labelWide: CGFloat = 120
    static let labelNarrow: CGFloat = 78
    /// A count's cell in the summary: its mark and up to three digits.
    static let countWide: CGFloat = 52
    static let countNarrow: CGFloat = 35
    /// A one-line row: a family, a check that passed, a summary field.
    static let rowHeight: CGFloat = 24
    /// A passed check's reference, at the right of its title.
    static let reference: CGFloat = 150
}

/// A button's label, as wide as its row when the buttons are stacked: stacked
/// buttons are all the same width.
struct QCButtonLabel: View {
    let title: String
    let fill: Bool

    var body: some View {
        Text(verbatim: title).frame(maxWidth: fill ? .infinity : nil)
    }
}

/// Buttons side by side at the right where they fit; otherwise stacked, each
/// the whole width, the last one at the bottom.
struct QCButtonRow<Buttons: View>: View {
    var spacing: CGFloat = 6
    @ViewBuilder let buttons: (_ fill: Bool) -> Buttons

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: spacing) {
                Spacer(minLength: 0)
                buttons(false)
            }
            VStack(spacing: spacing) {
                buttons(true)
            }
            .frame(maxWidth: .infinity)
        }
    }
}

/// A scrolling area whose foot fades out while rows are hidden below it, as
/// the pane tab bars fade an end that hides tabs: a row cut by the pinned
/// footer reads as going on.
struct QCScrollArea<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var hidesBelow = false

    var body: some View {
        ScrollView {
            content
                .onGeometryChange(for: Bool.self) { proxy in
                    let visible = proxy.bounds(of: .scrollView)?.height ?? .infinity
                    return proxy.frame(in: .scrollView).maxY > visible + 0.5
                } action: { hidesBelow = $0 }
        }
        .mask {
            VStack(spacing: 0) {
                Color.black
                LinearGradient(colors: [.black, hidesBelow ? .clear : .black],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: ScrollEdgeFade.fade)
            }
        }
    }
}

// MARK: Chrome

/// A group as the inspector draws them: a faint fill, a hairline border, its
/// rows separated by hairlines.
struct QCBox<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.text1.opacity(0.035), in: RoundedRectangle(cornerRadius: 5))
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.divider))
    }
}

/// The hairline between two rows of a box, from `leading` to the edge.
struct QCRule: View {
    var leading: CGFloat = 0

    var body: some View {
        Theme.divider.frame(height: 1).padding(.leading, leading)
    }
}

/// The small uppercase title over a box, and what sits at its right.
struct QCSectionHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(verbatim: title)
                .consoleLabel(9)
                .lineLimit(1)
            Spacer(minLength: 0)
            trailing
        }
        .frame(height: 18)
        .padding(.horizontal, 2)
    }
}

extension QCSectionHeader where Trailing == EmptyView {
    init(title: String) {
        self.init(title: title) { EmptyView() }
    }
}

// MARK: Marks

/// The app's status marks: the family lights of the status bar strip, and
/// the check symbols the report has always used.
enum QCMarks {
    static func light(_ light: DCPQCMatrixState.Light) -> some View {
        Group {
            switch light {
            case .error: RoundedRectangle(cornerRadius: 1).fill(DCPPalette.error).rotationEffect(.degrees(45))
            case .warning: RoundedRectangle(cornerRadius: 1).fill(DCPPalette.warning).rotationEffect(.degrees(45))
            case .ok: Circle().fill(DCPPalette.conformant)
            case .notChecked: Circle().strokeBorder(Theme.text3, lineWidth: 1.2)
            }
        }
        .frame(width: 7, height: 7)
        .frame(width: QCGrid.mark)
    }

    /// `dimmed`: grey, for a count of none.
    static func check(_ status: DCPValidator.CheckResult.Status, dimmed: Bool = false) -> some View {
        let (symbol, colour): (String, Color) = {
            switch status {
            case .fail: return ("xmark.octagon.fill", DCPPalette.error)
            case .warn: return ("exclamationmark.triangle.fill", DCPPalette.warning)
            case .note: return ("info.circle", Theme.text2)
            case .pass: return ("checkmark.circle.fill", DCPPalette.conformant)
            case .skipped: return ("minus.circle", Theme.text3)
            }
        }()
        return Image(systemName: symbol)
            .font(.system(size: 10.5))
            .foregroundStyle(dimmed ? Theme.text3.opacity(0.6) : colour)
            .frame(width: QCGrid.mark)
    }

    static func colour(_ level: DCPValidator.Level) -> Color {
        switch level {
        case .error: return DCPPalette.error
        case .warning: return DCPPalette.warning
        default: return Theme.text2
        }
    }

    static func colour(_ result: QCWording.Result) -> Color {
        switch result {
        case .errors: return DCPPalette.error
        case .warnings: return DCPPalette.warning
        default: return Theme.text3
        }
    }
}

// MARK: - The summary

/// One label and its value, on the summary's two columns.
struct QCField<Value: View>: View {
    let label: String
    /// The label column, the same for every field of a group.
    let labelWidth: CGFloat
    @ViewBuilder let value: Value

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: label)
                .font(Theme.ui(10.5))
                .foregroundStyle(Theme.text2)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(Text(verbatim: label))
                .frame(width: labelWidth, alignment: .leading)
            value
                .font(Theme.ui(11.5))
                .foregroundStyle(Theme.text1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, QCGrid.inset)
        .padding(.vertical, 4)
        .frame(minHeight: QCGrid.rowHeight)
    }
}

/// A finished run at a glance: which package, the verdict, the counts, how
/// deep it looked, the keys, and where the report went.
struct QCSummaryGroup: View {
    @ObservedObject var session: DCPQCSession
    let report: DCPValidator.Report
    let narrow: Bool

    /// The labels of the fields, in the interface's language.
    private var labels: [String] {
        [String(localized: "Package"), String(localized: "Standard"), String(localized: "Checks"),
         String(localized: "Analysis"), String(localized: "Keys"), String(localized: "Report")]
    }

    /// As wide as the longest label, up to the column's cap: every field one
    /// line, and as much room for the values as the language leaves.
    private var labelWidth: CGFloat {
        QCSummaryGroup.labelWidth(for: labels, cap: narrow ? QCGrid.labelNarrow : QCGrid.labelWide)
    }

    static func labelWidth(for labels: [String], cap: CGFloat) -> CGFloat {
        let font = Theme.NSFonts.ui(10.5)
        let widest = labels.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? cap
        return min(cap, widest.rounded(.up) + 2)
    }

    var body: some View {
        let counts = QCWording.Counts(report: report)
        let labelWidth = labelWidth
        QCBox {
            // The verdict heads the group across its whole width: the one
            // line read first, never wrapped into a narrow value column.
            verdict(counts)
                .padding(.horizontal, QCGrid.inset)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, minHeight: QCGrid.rowHeight + 4, alignment: .leading)
            QCRule()
            QCField(label: String(localized: "Package"), labelWidth: labelWidth) {
                Text(verbatim: report.packageName.isEmpty
                     ? session.packageURL?.lastPathComponent ?? "" : report.packageName)
                    .font(Theme.mono(10.5))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(Text(verbatim: session.packageURL?.path ?? report.packageName))
            }
            QCRule()
            QCField(label: String(localized: "Standard"), labelWidth: labelWidth) {
                Text(verbatim: standard)
                    .font(Theme.mono(10.5))
                    .lineLimit(1)
            }
            QCRule()
            QCField(label: String(localized: "Checks"), labelWidth: labelWidth) {
                countCells(counts)
            }
            QCRule()
            QCField(label: String(localized: "Analysis"), labelWidth: labelWidth) {
                Text(verbatim: report.deepAnalysisRan ? String(localized: "Deep") : String(localized: "Standard"))
                    .lineLimit(1)
                    .help(report.deepAnalysisLabel)
            }
            if let note = session.keysNote {
                QCRule()
                QCField(label: String(localized: "Keys"), labelWidth: labelWidth) {
                    Label(note, systemImage: session.keysMissing ? "lock.fill" : "lock.open.fill")
                        .foregroundStyle(session.keysMissing ? DCPPalette.warning : Theme.text1)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(note)
                }
            }
            QCRule()
            reportRow
        }
    }

    private var standard: String {
        guard let package = report.package else { return "\u{2014}" }
        let parts = [package.standard, package.packageType].filter { !$0.isEmpty }
        return parts.isEmpty ? "\u{2014}" : parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func verdict(_ counts: QCWording.Counts) -> some View {
        let colour: Color = report.toolFailed || counts.warnings > 0 && counts.failed == 0
            ? DCPPalette.warning : counts.failed > 0 ? DCPPalette.error : DCPPalette.conformant
        let symbol = report.toolFailed ? "exclamationmark.triangle.fill"
            : counts.failed > 0 ? "xmark.seal.fill" : "checkmark.seal.fill"
        VStack(alignment: .leading, spacing: 3) {
            Label(QCWording.verdict(report), systemImage: symbol)
                .font(Theme.ui(12, weight: .semibold))
                .foregroundStyle(colour)
                .lineLimit(1)
                .help(QCWording.sentence(report))
            if let toolError = report.toolError {
                Text(verbatim: toolError)
                    .font(Theme.ui(10.5))
                    .foregroundStyle(DCPPalette.warning)
                    .lineLimit(3)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(toolError)
            }
        }
    }

    /// Errors, warnings and passed: each a mark and a number in a column of
    /// its own, the words on hover.
    private func countCells(_ counts: QCWording.Counts) -> some View {
        HStack(spacing: 0) {
            // A zero is grey, its mark too: a red cross beside a 0 reads as
            // an error at a glance.
            cell(QCMarks.check(.fail, dimmed: counts.failed == 0), counts.failed, QCWording.errors(counts.failed),
                 colour: counts.failed > 0 ? DCPPalette.error : Theme.text3)
            cell(QCMarks.check(.warn, dimmed: counts.warnings == 0), counts.warnings,
                 QCWording.warnings(counts.warnings),
                 colour: counts.warnings > 0 ? DCPPalette.warning : Theme.text3)
            cell(QCMarks.check(.pass, dimmed: counts.passed == 0), counts.passed, QCWording.passed(counts.passed),
                 colour: counts.passed > 0 ? Theme.text1 : Theme.text3)
            Spacer(minLength: 0)
        }
    }

    private func cell(_ mark: some View, _ count: Int, _ words: String, colour: Color) -> some View {
        HStack(spacing: 3) {
            mark
            Text(verbatim: String(count))
                .font(Theme.mono(10.5, weight: .medium))
                .foregroundStyle(colour)
                .lineLimit(1)
        }
        .frame(width: narrow ? QCGrid.countNarrow : QCGrid.countWide, alignment: .leading)
        .help(words)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(words)
    }

    @ViewBuilder
    private var reportRow: some View {
        if let saved = session.savedReportURL {
            VStack(alignment: .leading, spacing: 0) {
                QCField(label: String(localized: "Report"), labelWidth: labelWidth) {
                    Text(verbatim: saved.lastPathComponent)
                        .font(Theme.mono(10.5))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(Text(verbatim: saved.path))
                }
                buttonRow { fill in
                    Button { NSWorkspace.shared.open(saved) } label: {
                        QCButtonLabel(title: String(localized: "Open"), fill: fill)
                    }
                    .buttonStyle(.console(height: 20))
                    Button { NSWorkspace.shared.activateFileViewerSelecting([saved]) } label: {
                        QCButtonLabel(title: String(localized: "Show in Finder"), fill: fill)
                    }
                    .buttonStyle(.console(height: 20))
                }
            }
        } else if let error = session.saveError {
            VStack(alignment: .leading, spacing: 0) {
                QCField(label: String(localized: "Report"), labelWidth: labelWidth) {
                    Label(String(localized: "Not saved"), systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(DCPPalette.warning)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(String(localized: "The report could not be written beside the package: \(error)"))
                }
                buttonRow { fill in
                    Button { QCResultView.saveReport(report) } label: {
                        QCButtonLabel(title: String(localized: "Save Report…"), fill: fill)
                    }
                    .buttonStyle(.console(height: 20))
                }
            }
        } else {
            QCField(label: String(localized: "Report"), labelWidth: labelWidth) {
                Text(verbatim: "\u{2014}").foregroundStyle(Theme.text3)
            }
        }
    }

    /// Small buttons at the right of the box, side by side where they fit,
    /// otherwise stacked at the same width.
    private func buttonRow<Buttons: View>(@ViewBuilder _ buttons: @escaping (_ fill: Bool) -> Buttons) -> some View {
        QCButtonRow(spacing: 4, buttons: buttons)
            .padding(.horizontal, QCGrid.inset)
            .padding(.bottom, 6)
    }
}

// MARK: - The checks, family by family

/// Every check of the report, family by family in the matrix's order: one
/// row per family, its checks under it when it is open. Families that need
/// reading are open; the ones that passed are folded. With a family chosen
/// in the status bar's strip, only that one is shown.
struct QCFamilyTable: View {
    let report: DCPValidator.Report
    @Binding var focused: DCPQCFamily?
    let narrow: Bool
    /// The table's width, measured by its container; 0 when not known.
    var width: CGFloat = 0
    @State private var expanded: Set<DCPQCFamily> = []
    @State private var seeded = false

    var body: some View {
        let byFamily = Dictionary(grouping: report.groups, by: { DCPQCFamily.of($0) })
        let state = DCPQCMatrixState(report: report)
        let families = DCPQCFamily.allCases.filter { focused == nil || $0 == focused }
        VStack(alignment: .leading, spacing: 4) {
            QCSectionHeader(title: String(localized: "Checks")) {
                if focused != nil {
                    Button(String(localized: "Show All Families")) { focused = nil }
                        .buttonStyle(.console(height: 18))
                }
            }
            QCBox {
                ForEach(Array(families.enumerated()), id: \.element) { index, family in
                    if index > 0 { QCRule() }
                    familyBlock(family, groups: byFamily[family] ?? [], light: state.light(family))
                }
            }
        }
        .onAppear(perform: seed)
        .onChange(of: report.packageName) { _, _ in seeded = false; seed() }
    }

    /// Open what needs reading, once per report.
    private func seed() {
        guard !seeded else { return }
        seeded = true
        let state = DCPQCMatrixState(report: report)
        expanded = Set(DCPQCFamily.allCases.filter { state.light($0) == .error || state.light($0) == .warning })
    }

    @ViewBuilder
    private func familyBlock(_ family: DCPQCFamily, groups: [DCPValidator.CheckGroup],
                             light: DCPQCMatrixState.Light) -> some View {
        let isOpen = focused == family || expanded.contains(family)
        QCFamilyRow(family: family, light: light, result: QCWording.Result(QCWording.Counts(groups)),
                    tally: QCWording.tally(QCWording.Counts(groups)), isOpen: isOpen, narrow: narrow) {
            if expanded.contains(family) { expanded.remove(family) } else { expanded.insert(family) }
        }
        if isOpen {
            if groups.isEmpty {
                QCRule(leading: QCGrid.inset + QCGrid.checkIndent)
                Text(verbatim: String(localized: "Nothing of this family was checked in this package."))
                    .font(Theme.ui(11))
                    .foregroundStyle(Theme.text3)
                    .lineLimit(2)
                    .padding(.leading, QCGrid.inset + QCGrid.checkIndent)
                    .padding(.trailing, QCGrid.inset)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(groups) { group in
                QCRule(leading: QCGrid.inset + QCGrid.checkIndent)
                QCCheckRow(group: group, narrow: narrow, width: width)
            }
        }
    }
}

/// A family: chevron, mark, code, name, result — one line, on the grid. The
/// whole row opens and closes it.
struct QCFamilyRow: View {
    let family: DCPQCFamily
    let light: DCPQCMatrixState.Light
    let result: QCWording.Result
    let tally: String
    let isOpen: Bool
    let narrow: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: QCGrid.gap) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(Theme.text3)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
                    .frame(width: QCGrid.chevron)
                QCMarks.light(light)
                Text(verbatim: family.label)
                    .font(Theme.mono(9.5, weight: .semibold))
                    .foregroundStyle(Theme.text2)
                    .lineLimit(1)
                    .frame(width: QCGrid.code, alignment: .leading)
                Text(verbatim: family.title)
                    .font(Theme.ui(12, weight: .medium))
                    .foregroundStyle(Theme.text1)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(Text(verbatim: family.title))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: narrow ? result.number : result.text)
                    .font(Theme.ui(11).monospacedDigit())
                    .foregroundStyle(QCMarks.colour(result))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: narrow ? QCGrid.resultNarrow : QCGrid.resultWide, alignment: .trailing)
                    .help(tally)
            }
            .padding(.horizontal, QCGrid.inset)
            .frame(height: QCGrid.familyHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: "\(family.title), \(tally)"))
        .accessibilityAddTraits(isOpen ? [.isSelected] : [])
    }
}

/// A check, its mark under the family's code. One that passed (or did not
/// apply) is one line: title, and its reference in a column at the right —
/// in the title's tooltip in the narrow column. One that failed, warned or
/// noted something has its reference and source on a line under its title,
/// then its messages, a row each, in the status colour.
struct QCCheckRow: View {
    let group: DCPValidator.CheckGroup
    let narrow: Bool
    /// The table's width, for whether its messages' file names need a line
    /// of their own; 0 when not known, and they stay beside their words.
    var width: CGFloat = 0

    private var secondary: String {
        [group.reference, group.source.rawValue].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var body: some View {
        let messages = group.runs.flatMap(\.messages)
        if messages.isEmpty {
            line
        } else {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: QCGrid.gap) {
                    QCMarks.check(group.status)
                    VStack(alignment: .leading, spacing: 1) {
                        title(lines: narrow ? 2 : 1)
                        Text(verbatim: secondary)
                            .font(Theme.mono(9.5))
                            .foregroundStyle(Theme.text3)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(Text(verbatim: secondary))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, QCGrid.inset + QCGrid.checkIndent)
                .padding(.trailing, QCGrid.inset)
                .padding(.vertical, 5)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityText)
                // One form for all the messages of a check, so they stay on
                // a grid: the name on a line of its own as soon as one of them
                // could not show the end of its name beside its words.
                let available = width - QCGrid.inset - QCGrid.titleColumn - QCGrid.inset
                let stacked = width > 0 && QCMessageRow.oneLineWidth(group, messages) > available
                ForEach(messages) { message in
                    QCRule(leading: QCGrid.inset + QCGrid.titleColumn)
                    QCMessageRow(message: message, stacked: stacked)
                }
            }
        }
    }

    /// The one-line form, as high as a family row.
    private var line: some View {
        HStack(spacing: QCGrid.gap) {
            QCMarks.check(group.status)
            title(lines: 1)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !narrow {
                Text(verbatim: group.reference.isEmpty ? group.source.rawValue : group.reference)
                    .font(Theme.mono(9.5))
                    .foregroundStyle(Theme.text3)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: QCGrid.reference, alignment: .leading)
                    .help(Text(verbatim: secondary))
            }
        }
        .padding(.leading, QCGrid.inset + QCGrid.checkIndent)
        .padding(.trailing, QCGrid.inset)
        .frame(height: QCGrid.rowHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    /// One element per check for VoiceOver: its status in a word, its title,
    /// its reference — not the symbol's name.
    private var accessibilityText: String {
        [QCWording.status(group.status), group.name, secondary].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private func title(lines: Int) -> some View {
        let tooltip = narrow && !secondary.isEmpty ? "\(group.name)\n\(secondary)" : group.name
        return Text(verbatim: group.name)
            .font(Theme.ui(11.5))
            .foregroundStyle(group.status == .skipped ? Theme.text3 : Theme.text1)
            .lineLimit(lines)
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true)
            .help(Text(verbatim: tooltip))
    }
}

/// One message of a check, in its level's colour, on the title column. A
/// message naming a file stays on one line, the file name truncated in its
/// middle, or on a second line when the first could not show its end; a long
/// sentence wraps under itself. Each part can be selected; the whole text is
/// in the tooltip, and copied whole from the context menu.
struct QCMessageRow: View {
    let message: DCPValidator.CheckResult.Message
    /// The words on one line, the file name under them.
    var stacked = false

    /// How much of a file name's end must stay visible: what tells
    /// "…_reel1.mxf" from "…_reel2.mxf".
    static let keptEnd = 12

    /// Whether, at `width`, a message's words and the end of its file name
    /// do not fit on one line, for any of `messages`.
    static func needsOwnLineForNames(_ messages: [DCPValidator.CheckResult.Message], width: CGFloat) -> Bool {
        width > 0 && oneLineWidth(of: messages) > width
    }

    /// The width the widest of `messages` needs to show its words and the
    /// end of its file name on one line; 0 when none names a file.
    static func oneLineWidth(of messages: [DCPValidator.CheckResult.Message]) -> CGFloat {
        let font = Theme.NSFonts.ui(11)
        func measure(_ text: String) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: font]).width
        }
        return messages.reduce(0) { widest, message in
            guard let parts = QCWording.fileName(in: message.text) else { return widest }
            let end = parts.name.count > keptEnd ? "\u{2026}" + parts.name.suffix(keptEnd) : parts.name
            return max(widest, measure(parts.before) + measure(end) + measure(parts.after) + 2)
        }
    }

    /// `oneLineWidth` for a check, measured once: a resize then only compares
    /// two numbers, however many messages the check has. Keyed on the check
    /// and its messages' count and ends, which a new report changes.
    @MainActor
    static func oneLineWidth(_ group: DCPValidator.CheckGroup,
                             _ messages: [DCPValidator.CheckResult.Message]) -> CGFloat {
        let key = "\(group.id)#\(messages.count)#\(messages.first?.text ?? "")#\(messages.last?.text ?? "")"
        if let known = measured[key] { return known }
        if measured.count > 2_000 { measured.removeAll() }
        let width = oneLineWidth(of: messages)
        measured[key] = width
        return width
    }

    @MainActor private static var measured: [String: CGFloat] = [:]

    /// The words keep their place; only the file name gives way, in its
    /// middle — beside the words, or under them when that would hide the end
    /// of the name.
    @ViewBuilder
    private var content: some View {
        if let parts = QCWording.fileName(in: message.text) {
            if stacked {
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: parts.before.trimmingCharacters(in: .whitespaces))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    HStack(spacing: 0) {
                        Text(verbatim: parts.name).lineLimit(1).truncationMode(.middle)
                        if !parts.after.isEmpty {
                            Text(verbatim: parts.after).lineLimit(1).truncationMode(.tail)
                        }
                    }
                }
                .textSelection(.enabled)
            } else {
                HStack(spacing: 0) {
                    if !parts.before.isEmpty {
                        Text(verbatim: parts.before).lineLimit(1).layoutPriority(2)
                    }
                    Text(verbatim: parts.name).lineLimit(1).truncationMode(.middle)
                    if !parts.after.isEmpty {
                        Text(verbatim: parts.after).lineLimit(1).layoutPriority(1)
                    }
                }
                .textSelection(.enabled)
            }
        } else {
            Text(verbatim: message.text)
                .lineLimit(3)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    var body: some View {
        content
            .font(Theme.ui(11))
            .foregroundStyle(QCMarks.colour(message.level))
            .help(Text(verbatim: message.text))
            .contextMenu {
                Button(String(localized: "Copy")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(message.text, forType: .string)
                }
            }
            .padding(.leading, QCGrid.inset + QCGrid.titleColumn)
            .padding(.trailing, QCGrid.inset)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
    }
}

// MARK: - A run in progress

/// The package being checked: its name, the overall bar, the time spent and
/// the time left.
struct QCRunGroup: View {
    @ObservedObject var session: DCPQCSession

    var body: some View {
        let p = session.progress
        QCBox {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: session.packageURL?.lastPathComponent ?? "")
                    .font(Theme.ui(12, weight: .semibold))
                    .foregroundStyle(Theme.text1)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(Text(verbatim: session.packageURL?.path ?? ""))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: QCProgressView.percent(p.fraction))
                    .font(Theme.mono(11, weight: .medium))
                    .foregroundStyle(Theme.text1)
                    .fixedSize()
            }
            .padding(.horizontal, QCGrid.inset)
            .padding(.top, 7)
            ProgressView(value: p.fraction)
                .progressViewStyle(.linear)
                .padding(.horizontal, QCGrid.inset)
                .padding(.vertical, 4)
            HStack(spacing: 8) {
                if let started = session.startedAt {
                    TimelineView(.periodic(from: started, by: 1)) { context in
                        Text(verbatim: String(localized: "Elapsed \(QCProgressView.clock(context.date.timeIntervalSince(started)))"))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                Text(verbatim: remaining)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
            // Proportional, digits tabular: both fit the narrow column.
            .font(Theme.ui(10.5).monospacedDigit())
            .foregroundStyle(Theme.text2)
            .padding(.horizontal, QCGrid.inset)
            .padding(.bottom, 7)
        }
    }

    private var remaining: String {
        guard let remaining = session.estimate.remaining else {
            return String(localized: "Estimating time left…")
        }
        return String(localized: "About \(QCProgressView.duration(remaining)) left")
    }
}

/// The stages of a run, one row each, every row the same height from the
/// start: they fill in, nothing moves.
struct QCStageTable: View {
    @ObservedObject var session: DCPQCSession

    var body: some View {
        let p = session.progress
        let hashing = QCProgressView.hashingDetail(p, throughput: session.estimate.throughput)
        VStack(alignment: .leading, spacing: 4) {
            QCSectionHeader(title: String(localized: "Stages"))
            QCBox {
                row(.keys, String(localized: "Content keys"), session.keysNote
                    ?? (p.state(.keys) == .done ? String(localized: "Not encrypted") : nil))
                QCRule()
                row(.clairMeta, String(localized: "ClairMeta (structure, hashes, naming)"),
                    hashing ?? QCProgressView.clairMetaDetail(p),
                    fraction: hashing != nil && p.hashingFileSize > 0
                        ? Double(p.hashingFileDone) / Double(p.hashingFileSize) : nil)
                QCRule()
                row(.picture, String(localized: "JPEG 2000 frames"), QCProgressView.pictureDetail(p))
                QCRule()
                row(.fonts, String(localized: "Subtitle fonts"), nil)
                QCRule()
                row(.signatures, String(localized: "Signatures"), nil)
                QCRule()
                row(.report, String(localized: "Report beside the package"), nil)
            }
        }
    }

    private func row(_ stage: QCProgress.Stage, _ title: String, _ detail: String?,
                     fraction: Double? = nil) -> some View {
        let state = session.progress.state(stage)
        return HStack(alignment: .firstTextBaseline, spacing: QCGrid.gap) {
            Color.clear.frame(width: QCGrid.chevron, height: 1)
            Group {
                switch state {
                case .waiting:
                    Image(systemName: "circle").foregroundStyle(Theme.text3)
                case .running:
                    ProgressView().controlSize(.mini)
                case .done:
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(DCPPalette.conformant)
                }
            }
            .font(.system(size: 10.5))
            .frame(width: QCGrid.mark)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: title)
                    .font(Theme.ui(11.5))
                    .foregroundStyle(state == .waiting ? Theme.text3 : Theme.text1)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(Text(verbatim: title))
                // Reserved even when empty: the row does not grow when its
                // stage starts.
                Text(verbatim: detail ?? " ")
                    .font(Theme.mono(9.5))
                    .foregroundStyle(Theme.text2)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(Text(verbatim: detail ?? ""))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, QCGrid.inset)
        .padding(.vertical, 5)
        .overlay(alignment: .bottom) {
            // The file being hashed, as a hairline bar along the row's foot.
            if let fraction {
                GeometryReader { geo in
                    Theme.text2.opacity(0.7)
                        .frame(width: geo.size.width * min(1, max(0, fraction)), height: 2)
                }
                .frame(height: 2)
                .padding(.leading, QCGrid.inset + QCGrid.titleColumn)
                .padding(.trailing, QCGrid.inset)
                .padding(.bottom, 2)
            }
        }
    }
}

// MARK: - The footer

/// The tab's actions, pinned under a hairline: side by side where they fit,
/// the primary one at the right; one above the other, each the whole width,
/// the primary one at the bottom, in the narrow column. Every button the same
/// height.
struct QCFooter<Buttons: View>: View {
    let padding: CGFloat
    /// Secondary first, primary last.
    @ViewBuilder let buttons: (_ fill: Bool) -> Buttons

    var body: some View {
        VStack(spacing: 0) {
            QCRule()
            QCButtonRow(spacing: 8, buttons: buttons)
                .padding(.horizontal, padding)
                .padding(.vertical, 8)
        }
        .background(Theme.panel)
    }
}
