import SwiftUI
import AlphaSubDCPRead

// MARK: - Installing ClairMeta from inside the app
//
// QC is the reason most operators open AlphaDCP at all, and until now the app's
// answer to a machine without ClairMeta was a sentence telling them to run
// `pip3 install clairmeta` in Terminal — which fails on a current Mac, because
// a Homebrew or python.org interpreter refuses to install into itself (PEP
// 668). The next step an operator finds on their own is
// `--break-system-packages`.
//
// `ClairMetaInstaller` sidesteps all of it by building an environment the app
// owns. This sheet is the front for it: one button, the log as it happens, and
// a plain statement of where the files went.

struct ClairMetaInstallSheet: View {

    @Environment(\.dismiss) private var dismiss

    @State private var lines: [String] = []
    @State private var isRunning = false
    @State private var failure: String?
    @State private var finished = false
    /// Re-probed after an install so the sheet reports what the QC panel will
    /// actually see, not what the installer believes it did.
    @State private var isAvailable = DCPValidator.isAvailable
    /// This build carries its own ClairMeta and this Mac can run it. QC uses
    /// that one whatever is installed here, so offering to install another
    /// would be offering something that changes nothing.
    private let shipsWithTheApp = DCPValidator.bundledPython() != nil

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Install ClairMeta")
                .font(.title2).bold()

            Text("ClairMeta is the open-source DCP validator that AlphaDCP's QC checks run. AlphaDCP installs it into a Python environment of its own, under Application Support — your system Python is left alone, and removing it here removes everything that was installed.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            statusLine

            if !lines.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                                Text(line)
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(index)
                            }
                        }
                        .padding(6)
                    }
                    .frame(height: 220)
                    .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.4)))
                    .onChange(of: lines.count) { _, count in
                        // pip is verbose and the interesting part is the end.
                        withAnimation { proxy.scrollTo(count - 1, anchor: .bottom) }
                    }
                }
            }

            if let failure {
                Text(failure)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if ClairMetaInstaller.isInstalledHere {
                    Button("Remove", role: .destructive) { remove() }
                        .disabled(isRunning)
                }
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(installTitle) { install() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isRunning || shipsWithTheApp)
            }
        }
        .padding(20)
        .frame(width: 620)
    }

    private var installTitle: String {
        if isRunning { return String(localized: "Installing…") }
        return isAvailable
            ? String(localized: "Reinstall / Update")
            : String(localized: "Install")
    }

    @ViewBuilder
    private var statusLine: some View {
        HStack(spacing: 8) {
            if isRunning {
                ProgressView().controlSize(.small)
                Text("Working — this can take a few minutes the first time.")
            } else if shipsWithTheApp {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("ClairMeta ships inside AlphaDCP on this Mac — there is nothing to install.")
            } else if isAvailable {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text(finished
                     ? String(localized: "ClairMeta is installed and QC is ready.")
                     : String(localized: "ClairMeta is available — QC checks can run."))
            } else {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("ClairMeta is not installed, so QC checks cannot run.")
            }
        }
        .font(.callout)
    }

    private func install() {
        isRunning = true
        failure = nil
        finished = false
        lines = []
        Task {
            do {
                try await ClairMetaInstaller.install { line in
                    lines.append(line)
                }
                finished = true
            } catch {
                failure = error.localizedDescription
            }
            // The validator's own probe is the authority on whether QC can run:
            // an install that "succeeded" but cannot be imported must not leave
            // this sheet claiming success.
            isAvailable = DCPValidator.resolvePython() != nil
            isRunning = false
        }
    }

    private func remove() {
        do {
            try ClairMetaInstaller.uninstall()
            lines = [String(localized: "Removed.")]
            finished = false
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
        isAvailable = DCPValidator.resolvePython() != nil
    }
}
