import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AlphaSubDCPRead

// MARK: - Progress

/// The detailed progress of a QC run: the overall bar with the time spent and
/// the time left, then one row per stage saying what it is doing now.
struct QCProgressView: View {
    @ObservedObject var session: DCPQCSession
    /// Smaller type, for the main window's form.
    var compact = false

    var body: some View {
        let p = session.progress
        VStack(alignment: .leading, spacing: compact ? 6 : 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(session.packageURL?.lastPathComponent ?? "")
                        .font(compact ? .caption.weight(.semibold) : .headline)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(Self.percent(p.fraction))
                        .font(Theme.mono(compact ? 10.5 : 13, weight: .medium))
                }
                ProgressView(value: p.fraction)
                    .progressViewStyle(.linear)
                HStack {
                    if let started = session.startedAt {
                        TimelineView(.periodic(from: started, by: 1)) { context in
                            Text(verbatim: String(localized: "Elapsed \(Self.clock(context.date.timeIntervalSince(started)))"))
                        }
                    }
                    Spacer()
                    Text(remainingText)
                }
                .font(Theme.mono(10.5))
                .foregroundStyle(Theme.text2)
            }

            VStack(alignment: .leading, spacing: compact ? 3 : 6) {
                stageRow(.keys, title: String(localized: "Content keys"), detail: session.keysNote
                         ?? (p.state(.keys) == .done ? String(localized: "Not encrypted") : nil))
                stageRow(.clairMeta, title: String(localized: "ClairMeta (structure, hashes, naming)"),
                         detail: Self.clairMetaDetail(p))
                if let hashing = Self.hashingDetail(p, throughput: session.estimate.throughput) {
                    subRow(hashing, fraction: p.hashingFileSize > 0
                           ? Double(p.hashingFileDone) / Double(p.hashingFileSize) : nil)
                }
                stageRow(.picture, title: String(localized: "JPEG 2000 frames"), detail: Self.pictureDetail(p))
                stageRow(.fonts, title: String(localized: "Subtitle fonts"), detail: nil)
                stageRow(.signatures, title: String(localized: "Signatures"), detail: nil)
                stageRow(.report, title: String(localized: "Report beside the package"), detail: nil)
            }
            .font(compact ? .caption : .callout)
        }
    }

    private var remainingText: String {
        guard let remaining = session.estimate.remaining else {
            return String(localized: "Estimating time left…")
        }
        return String(localized: "About \(Self.duration(remaining)) left")
    }

    static func clairMetaDetail(_ p: QCProgress) -> String? {
        switch p.state(.clairMeta) {
        case .waiting: return nil
        case .done: return String(localized: "Done")
        case .running:
            if p.parsing || p.moduleCount == 0 { return String(localized: "Reading the package") }
            return String(localized: "\(p.module ?? "") (\(String(p.moduleIndex + 1)) of \(String(p.moduleCount)))")
        }
    }

    static func hashingDetail(_ p: QCProgress, throughput: Double?) -> String? {
        guard p.state(.clairMeta) == .running, p.packageBytes > 0, p.hashedBytes > 0,
              p.hashedBytes < p.packageBytes else { return nil }
        let file = p.hashingFile ?? ""
        var text = String(localized: "Hashing \(file) — \(Self.bytes(p.hashedBytes)) of \(Self.bytes(p.packageBytes))")
        if let rate = throughput, rate > 0 {
            text += " · " + Self.bytes(Int64(rate)) + "/s"
        }
        return text
    }

    static func pictureDetail(_ p: QCProgress) -> String? {
        switch p.state(.picture) {
        case .waiting: return nil
        case .done: return p.deep ? String(localized: "Every frame read") : String(localized: "Sample of frames read")
        case .running:
            guard p.pictureCount > 0 else { return String(localized: "Opening the picture track files") }
            if p.deep, p.pictureFrames > 0 {
                return String(localized: "Track file \(String(p.pictureIndex + 1)) of \(String(p.pictureCount)) · frame \(String(p.pictureFrame)) of \(String(p.pictureFrames))")
            }
            return String(localized: "Track file \(String(p.pictureIndex + 1)) of \(String(p.pictureCount))")
        }
    }

    private func stageRow(_ stage: QCProgress.Stage, title: String, detail: String?) -> some View {
        let state = session.progress.state(stage)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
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
            .frame(width: 16)
            // The detail beside the stage where it fits, under it in the
            // navigator's narrow column.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    stageTitle(title, state: state)
                    // Counted short, so a long detail (a track file's name)
                    // truncates on this line rather than flipping the row
                    // onto two lines as it changes.
                    if let detail {
                        stageDetail(detail)
                            .frame(minWidth: 0, idealWidth: Self.oneLineTextIdeal, alignment: .leading)
                    }
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: 1) {
                    stageTitle(title, state: state)
                        .fixedSize(horizontal: false, vertical: true)
                    if let detail { stageDetail(detail) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func stageTitle(_ title: String, state: QCProgress.State) -> some View {
        Text(title)
            .foregroundStyle(state == .waiting ? Theme.text3 : Theme.text1)
    }

    private func stageDetail(_ detail: String) -> some View {
        Text(detail)
            .foregroundStyle(Theme.text2)
            .lineLimit(1).truncationMode(.middle)
    }

    private func subRow(_ text: String, fraction: Double?) -> some View {
        HStack(spacing: 8) {
            Color.clear.frame(width: 16, height: 1)
            // The bar beside the text where it fits, under it otherwise.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text(text).foregroundStyle(Theme.text2).lineLimit(1).truncationMode(.middle)
                        // As the detail above: one truncating line, whatever
                        // file is being hashed.
                        .frame(minWidth: 0, idealWidth: Self.oneLineTextIdeal, alignment: .leading)
                    if let fraction {
                        ProgressView(value: min(1, fraction)).frame(width: 80).controlSize(.small)
                    }
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(text).foregroundStyle(Theme.text2).lineLimit(2).truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                    if let fraction {
                        ProgressView(value: min(1, fraction)).controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .font(Theme.mono(10.5))
    }

    /// The width a truncating text counts for when the one-line layout is
    /// chosen (`ViewThatFits` measures texts untruncated): enough to be
    /// worth reading, so a narrow column still stacks.
    static let oneLineTextIdeal: CGFloat = 120

    static func percent(_ fraction: Double) -> String {
        "\(Int((fraction * 100).rounded(.down))) %"
    }

    /// "02:13", or "1:02:13" past the hour.
    static func clock(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
            : String(format: "%02d:%02d", s / 60, s % 60)
    }

    /// "40 s", "4 min", "1 h 05 min".
    static func duration(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded()))
        if s < 60 { return String(localized: "\(String(max(5, (s + 4) / 5 * 5))) s") }
        let minutes = (s + 30) / 60
        if minutes < 60 { return String(localized: "\(String(minutes)) min") }
        return String(localized: "\(String(minutes / 60)) h \(String(format: "%02d", minutes % 60)) min")
    }

    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}

// MARK: - Result

/// The verdict of a finished run, where its report was written, and the
/// findings that matter most.
/// The checks after an export that are waiting their turn — and, while no
/// check runs, the button that lets the first of them take the place of
/// the result on show. Nothing when none waits.
struct QCWaitingLine: View {
    @ObservedObject var session: DCPQCSession

    var body: some View {
        if !session.waitingPackages.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                let names = session.waitingPackages.map(\.lastPathComponent).joined(separator: ", ")
                Label(String(localized: "Checked next: \(names)"), systemImage: "clock")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if !session.isRunning {
                    Button(String(localized: "Check Now")) { session.checkNextWaiting() }
                        .controlSize(.small)
                }
            }
        }
    }
}

struct QCResultView: View {
    @ObservedObject var session: DCPQCSession
    var compact = false

    var body: some View {
        if let qc = session.report {
            VStack(alignment: .leading, spacing: 6) {
                if let toolError = qc.toolError {
                    Label(toolError, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(DCPPalette.warning).textSelection(.enabled)
                } else {
                    // Checks counted as the Quality Control tab counts them.
                    Label(QCWording.sentence(qc), systemImage: qc.valid ? "checkmark.seal.fill" : "xmark.seal.fill")
                        .foregroundStyle(qc.valid ? DCPPalette.conformant : DCPPalette.error)
                        .font(compact ? .caption.weight(.semibold) : .headline)
                }
                Label(qc.deepAnalysisLabel, systemImage: qc.deepAnalysisRan ? "eye.fill" : "eye.slash")
                    .font(.caption).foregroundStyle(Theme.text2)
                if let note = session.keysNote {
                    Label(note, systemImage: session.keysMissing ? "lock.fill" : "lock.open.fill")
                        .font(.caption).foregroundStyle(session.keysMissing ? DCPPalette.warning : Theme.text2)
                }
                savedRow(qc)
                if compact {
                    findings(qc)
                } else {
                    QCFamilyTable(report: qc, focused: $session.focusedFamily, narrow: false)
                        .padding(.top, 6)
                }
            }
            .font(compact ? .caption : .callout)
        }
    }

    @ViewBuilder
    private func savedRow(_ qc: DCPValidator.Report) -> some View {
        if let saved = session.savedReportURL {
            // One line where it fits; stacked in a narrow column.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    savedLabel
                    // Its own width, truncated when short of room, as
                    // before; counted short so a long name does not stack
                    // the row in a wide window.
                    savedName(saved)
                        .frame(minWidth: 0, idealWidth: QCProgressView.oneLineTextIdeal, alignment: .leading)
                    savedButtons(saved)
                }
                VStack(alignment: .leading, spacing: 3) {
                    savedLabel
                    savedName(saved)
                    HStack(spacing: 10) { savedButtons(saved) }
                }
            }
            .font(.caption)
        } else if let error = session.saveError {
            let failure = Label(String(localized: "The report could not be written beside the package: \(error)"),
                                systemImage: "exclamationmark.triangle")
                .foregroundStyle(DCPPalette.warning)
            let save = Button(String(localized: "Save Report…")) { Self.saveReport(qc) }
                .buttonStyle(.link)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { failure.fixedSize(); save }
                VStack(alignment: .leading, spacing: 3) {
                    failure.fixedSize(horizontal: false, vertical: true)
                    save
                }
            }
            .font(.caption)
        }
    }

    private var savedLabel: some View {
        Label(String(localized: "Report saved beside the package:"), systemImage: "doc.badge.arrow.up")
            .foregroundStyle(Theme.text2)
    }

    private func savedName(_ saved: URL) -> some View {
        Text(saved.lastPathComponent)
            .font(Theme.mono(10)).foregroundStyle(Theme.text2)
            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
    }

    @ViewBuilder
    private func savedButtons(_ saved: URL) -> some View {
        Button(String(localized: "Open")) { NSWorkspace.shared.open(saved) }
            .buttonStyle(.link)
        Button(String(localized: "Show in Finder")) {
            NSWorkspace.shared.activateFileViewerSelecting([saved])
        }
        .buttonStyle(.link)
    }

    @ViewBuilder
    private func findings(_ qc: DCPValidator.Report) -> some View {
        ForEach(qc.errors.prefix(20)) { f in
            Label("\(f.check): \(f.message)", systemImage: "xmark.octagon")
                .font(.caption).foregroundStyle(DCPPalette.error).textSelection(.enabled)
        }
        ForEach(qc.warnings.prefix(10)) { f in
            Label("\(f.check): \(f.message)", systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(DCPPalette.warning).textSelection(.enabled)
        }
        // Notes are shown, not folded away: "this asset could NOT be checked"
        // lives here, and it is the one line that stops a clean verdict from
        // being read as a guarantee.
        ForEach(qc.info.prefix(10)) { f in
            Label("\(f.check): \(f.message)", systemImage: "info.circle")
                .font(.caption).foregroundStyle(Theme.text2).textSelection(.enabled)
        }
    }

    static func saveReport(_ qc: DCPValidator.Report) {
        let save = NSSavePanel()
        save.nameFieldStringValue = "\(qc.packageName)_QC.html"
        save.allowedContentTypes = [.html]
        guard save.runModal() == .OK, let url = save.url else { return }
        if (try? Data(qc.htmlReport().utf8).write(to: url)) != nil {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
}

// MARK: - The Quality Control window

/// Window ▸ Quality Control: check any DCP, on its own, while the main window
/// goes on with something else. Drop a package folder or choose one.
struct QCWindowView: View {
    @ObservedObject var session: DCPQCSession
    @ObservedObject var model: AlphaDCPModel
    @AppStorage("dcpDeepAnalysis") private var deepAnalysis = true
    @State private var isDropTarget = false
    /// In its own window, a window's least size; in the main window's
    /// Quality Control tab, whatever the pane gives it.
    var isWindow = true
    @Environment(\.consoleAccent) private var accent

    /// The width the groups are laid out in: the table is "narrow" under
    /// `QCGrid.narrowBelow`.
    @State private var contentWidth: CGFloat = 0

    private var padding: CGFloat { isWindow ? 16 : 8 }
    private var narrow: Bool { contentWidth > 0 && contentWidth < QCGrid.narrowBelow }

    var body: some View {
        VStack(spacing: 0) {
            // A check after an export that waits behind the one shown here.
            if !session.waitingPackages.isEmpty {
                QCWaitingLine(session: session)
                    .padding(.horizontal, padding)
                    .padding(.vertical, 6)
            }
            // No row of family lights here: the table below lists every
            // family with the same marks, and the status bar keeps the strip.
            switch session.phase {
            case .idle:
                chooser
                    .padding(padding)
            case .running:
                QCScrollArea {
                    VStack(alignment: .leading, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            QCSectionHeader(title: String(localized: "Package"))
                            QCRunGroup(session: session)
                        }
                        QCStageTable(session: session)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(padding)
                }
                QCFooter(padding: padding) { fill in
                    Button(role: .cancel) { session.cancel() } label: {
                        QCButtonLabel(title: String(localized: "Cancel QC"), fill: fill)
                    }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.console(height: 24))
                }
            case .finished:
                QCScrollArea {
                    if let report = session.report {
                        VStack(alignment: .leading, spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                QCSectionHeader(title: String(localized: "Result"))
                                QCSummaryGroup(session: session, report: report, narrow: narrow)
                            }
                            QCFamilyTable(report: report, focused: $session.focusedFamily, narrow: narrow,
                                          width: contentWidth)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(padding)
                    }
                }
                footer
            case .cancelled:
                VStack(alignment: .leading, spacing: 4) {
                    QCSectionHeader(title: String(localized: "Result"))
                    QCBox {
                        Label(String(localized: "The QC was cancelled. No report was written."), systemImage: "stop.circle")
                            .font(Theme.ui(11.5))
                            .foregroundStyle(Theme.text2)
                            .padding(.horizontal, QCGrid.inset)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                    }
                }
                .padding(padding)
                Spacer(minLength: 0)
                footer
            }
        }
        // The width the groups get, measured outside them: what they lay
        // out never feeds back into it.
        .onGeometryChange(for: CGFloat.self) { $0.size.width - 2 * padding } action: { contentWidth = $0 }
        .frame(minWidth: isWindow ? 560 : 0, minHeight: isWindow ? 380 : 0)
        // To the window's edges, so its panel grey does too.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // The console look: the panel grey and AlphaDCP's accent, in the
        // appearance Settings choose.
        .background(Theme.panel)
        .consoleAccent(.dcp)
    }

    private var chooser: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "checkmark.seal")
                .font(.system(size: 40, weight: .thin)).foregroundStyle(Theme.text3)
            Text(model.importedPackageURL == nil
                 ? String(localized: "Drop a DCP folder here, or choose one.")
                 : String(localized: "Check the DCP open in AlphaDCP, or drop another one here."))
                .font(.headline)
                // Centred when it wraps, in the navigator; the window's
                // single line is left exactly as it was.
                .multilineTextAlignment(isWindow ? .leading : .center)
            Text(verbatim: String(localized: "ClairMeta and AlphaDCP's own checks run on it; the report is written beside the package. An encrypted package asks for its .dcpdig when its keys are not found."))
                .font(.caption).foregroundStyle(Theme.text2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            // The DCP open in the main window first: it is the one being
            // worked on, and the one a QC is most often for.
            if let imported = model.importedPackageURL {
                Button(String(localized: "Check \u{201C}\(imported.lastPathComponent)\u{201D}")) {
                    session.start(packageURL: imported, deep: deepAnalysis, sessionKeys: model.contentKeys)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.console(.primary, height: 24))
                .disabled(!DCPValidator.isAvailable)
                Button(String(localized: "Choose Another DCP…")) {
                    session.chooseAndStart(deep: deepAnalysis, sessionKeys: model.contentKeys)
                }
                .buttonStyle(.console(height: 24))
                .disabled(!DCPValidator.isAvailable)
            } else {
                Button(String(localized: "Choose a DCP…")) {
                    session.chooseAndStart(deep: deepAnalysis, sessionKeys: model.contentKeys)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.console(.primary, height: 24))
                .disabled(!DCPValidator.isAvailable)
            }
            Toggle(String(localized: "Deep analysis (every picture frame, every subtitle track)"), isOn: $deepAnalysis)
                .toggleStyle(.checkbox)
            if !DCPValidator.isAvailable {
                Label(String(localized: "ClairMeta not found — install with: pip3 install clairmeta"),
                      systemImage: "info.circle")
                    .font(.caption).foregroundStyle(Theme.text2)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            // A recessed drop well, outlined in the accent while a folder
            // is over it.
            RoundedRectangle(cornerRadius: 6)
                .fill(Theme.Tokens.fieldWell.color.opacity(0.6))
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(isDropTarget ? accent.color : Theme.recessBorder,
                              style: StrokeStyle(lineWidth: isDropTarget ? 2 : 1, dash: [6, 4]))
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTarget) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue
                else { return }
                Task { @MainActor in
                    session.start(packageURL: url, deep: deepAnalysis, sessionKeys: model.contentKeys)
                }
            }
            return true
        }
    }

    /// Check Again and Check Another DCP…, pinned under a hairline.
    private var footer: some View {
        QCFooter(padding: padding) { fill in
            if let url = session.packageURL {
                Button {
                    session.start(packageURL: url, deep: deepAnalysis, sessionKeys: model.contentKeys)
                } label: {
                    QCButtonLabel(title: String(localized: "Check Again"), fill: fill)
                }
                .buttonStyle(.console(height: 24))
            }
            Button {
                session.chooseAndStart(deep: deepAnalysis, sessionKeys: model.contentKeys)
            } label: {
                QCButtonLabel(title: String(localized: "Check Another DCP…"), fill: fill)
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.console(.primary, height: 24))
        }
    }
}
