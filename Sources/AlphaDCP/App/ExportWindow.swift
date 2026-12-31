import SwiftUI
import AlphaSubCore

// MARK: - Export
//
// The authoring panel ported from AlphaSub, with the job queue beside it.
//
// In AlphaSub this was a side window off the Export menu, because DCP writing
// was a guest feature. Here it is the app's whole purpose, so it is presented
// as the main modal action — but the split (build the request on the left,
// watch it run on the right) is kept, because a feature-length write is a
// long job and hiding its progress behind the sheet that started it is exactly
// how people end up double-clicking Export twice.

struct ExportWindow: View {
    @ObservedObject var document: AlphaDCPDocument
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HSplitView {
                DCPAuthoringPanel(document: document, model: document.jobs, naming: document.naming)
                    .frame(minWidth: 500, maxWidth: .infinity, maxHeight: .infinity)

                JobQueuePanel(queue: document.jobs)
                    .frame(minWidth: 260, idealWidth: 300, maxHeight: .infinity)
            }

            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(minWidth: 860, minHeight: 600)
    }
}

// MARK: - Queue

struct JobQueuePanel: View {
    @ObservedObject var queue: DCPJobQueue

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Queue").font(.headline)
                Spacer()
                if queue.jobs.contains(where: \.isTerminal) {
                    Button("Clear", action: queue.clearFinished)
                        .buttonStyle(.borderless)
                        .font(.callout)
                }
            }
            .padding(12)

            Divider()

            if queue.jobs.isEmpty {
                // Not ContentUnavailableView: its title is set in a large
                // bold face, and in a pane 260 points wide a translation of
                // "Nothing queued" broke over three lines.
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.system(size: 30))
                        .foregroundStyle(.secondary)
                    Text("Nothing queued")
                        .font(.headline)
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                    Text("Packages you write appear here.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(queue.jobs) { job in
                    JobRow(job: job) { queue.cancel(job.id) }
                }
                .listStyle(.inset)
            }
        }
    }
}

private struct JobRow: View {
    let job: DCPJobQueue.Job
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .foregroundStyle(tint)
                Text(job.title)
                    .font(.callout).bold()
                    .lineLimit(1)
                Spacer()
                if !job.isTerminal, job.state != .cancelling {
                    Button(action: onCancel) { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help("Cancel")
                }
            }

            Text(job.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)

            switch job.state {
            case .running:
                ProgressView(value: job.fraction)
                    .progressViewStyle(.linear)
                if !job.label.isEmpty {
                    Text(job.label).font(.caption2).foregroundStyle(.secondary)
                }
            case .cancelling:
                // Indeterminate on purpose: the fraction is the export's, and
                // the export is no longer what is happening.
                ProgressView()
                    .progressViewStyle(.linear)
                Text("Cancelling — stopping at the end of the current step…")
                    .font(.caption2).foregroundStyle(.orange)
            case .failed(let reason):
                // The reason is shown in full rather than truncated to a
                // status word: "failed" tells a lab nothing they can act on.
                Text(reason)
                    .font(.caption2)
                    .foregroundStyle(DCPPalette.error)
                    .fixedSize(horizontal: false, vertical: true)
            case .waiting:
                Text("Waiting").font(.caption2).foregroundStyle(.secondary)
            case .cancelled:
                Text("Cancelled").font(.caption2).foregroundStyle(.secondary)
            case .finished:
                Text("Done").font(.caption2).foregroundStyle(DCPPalette.conformant)
            }

            if let qc = job.qc { qcRow(qc) }
        }
        .padding(.vertical, 4)
    }

    /// The validation verdict, on the row the operator just watched finish.
    /// Icon and colour together, never colour alone.
    @ViewBuilder
    private func qcRow(_ qc: DCPJobQueue.Job.QC) -> some View {
        switch qc {
        case .waiting:
            Label(String(localized: "Waiting to be checked"), systemImage: "clock")
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .running:
            HStack(spacing: 5) {
                ProgressView().controlSize(.small)
                Text("Validating with ClairMeta…")
            }
            .font(.caption2).foregroundStyle(.secondary)
        case .done(let valid, let summary):
            Label(summary, systemImage: valid ? "checkmark.seal.fill" : "xmark.seal.fill")
                .font(.caption2)
                .foregroundStyle(valid ? DCPPalette.conformant : DCPPalette.error)
                .fixedSize(horizontal: false, vertical: true)
        case .toolFailed(let reason):
            // Not the package's fault — say which of the two is broken.
            Label(reason, systemImage: "wrench.and.screwdriver")
                .font(.caption2).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        case .cancelled:
            // Like a cancelled job: the same mark, in secondary.
            Label(String(localized: "The QC was cancelled. No report was written."), systemImage: "slash.circle")
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Icon and colour together — state is never carried by colour alone.
    private var icon: String {
        switch job.state {
        case .waiting:   return "clock"
        case .running:   return "arrow.triangle.2.circlepath"
        case .cancelling: return "hourglass"
        case .finished:  return "checkmark.circle.fill"
        case .cancelled: return "slash.circle"
        case .failed:    return "exclamationmark.octagon.fill"
        }
    }

    private var tint: Color {
        switch job.state {
        case .finished: return DCPPalette.conformant
        case .failed:   return DCPPalette.error
        case .running:  return DCPPalette.sound
        case .cancelling: return .orange
        default:        return .secondary
        }
    }
}
