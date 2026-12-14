import SwiftUI
import AppKit
import AlphaDCPKit

// MARK: - Certificates from Dolby, by serial number
//
// A booker is read a serial number over the phone. This sheet takes the
// numbers, asks Dolby's public certificate page what it has for each, shows
// the answer before anything is added — a number two products share is the
// operator's to settle, not ours — and files the certificate a KDM is
// addressed to as a screen of the site.
//
// It says what it sends and where. Serial numbers leave this Mac for
// dolbycustomer.com when Look Up is pressed, and at no other time.

struct DolbyCertificateSheet: View {
    @ObservedObject var store: KeyLibraryStore
    let siteID: UUID
    /// What was added, and what was not and why — for the site's details to
    /// show once the sheet is gone.
    let onDone: (KeyLibraryStore.ImportReport) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var text: String
    @State private var results: [DolbyCertificates.SerialResult]
    @State private var ticked: Set<String>

    /// `answer` opens the sheet on a lookup already made — for the render
    /// test, which must not go on the network.
    init(store: KeyLibraryStore, siteID: UUID, serials: String = "",
         answer: [DolbyCertificates.SerialResult] = [],
         onDone: @escaping (KeyLibraryStore.ImportReport) -> Void) {
        self.store = store
        self.siteID = siteID
        self.onDone = onDone
        _text = State(initialValue: serials)
        _results = State(initialValue: answer)
        _ticked = State(initialValue: answer.reduce(into: Set<String>()) { $0.formUnion($1.preselected) })
    }
    @State private var working: Working?
    @State private var problem: String?
    /// Downloads that failed, by file — kept on screen so the sheet does not
    /// close on a half-done job as if it were a whole one.
    @State private var failures: [(file: String, reason: String)] = []

    private enum Working { case lookingUp, fetching }

    private var siteName: String { store.library.site(id: siteID)?.name ?? "" }
    private var serials: [String] { DolbyCertificates.serials(in: text) }
    private var chosen: [DolbyCertificates.Offer] {
        results.flatMap(\.offers).filter { ticked.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Certificates from Dolby").font(.headline)
            Text("Dolby publishes the certificates of its servers and media blocks by serial number — Doremi's and NEC's IMS among them. Type the serial numbers of this site's screens, separated by commas or spaces.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(alignment: .top, spacing: 8) {
                TextField(String(localized: "Serial numbers — 234500, 340400…"), text: $text, axis: .vertical)
                    .lineLimit(2...4)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { lookUp() }
                    .disabled(working != nil)
                Button(String(localized: "Look Up")) { lookUp() }
                    .disabled(serials.isEmpty || working != nil)
                    .keyboardShortcut(results.isEmpty ? .defaultAction : nil)
            }
            HStack(spacing: 12) {
                Text("The serial numbers are sent to dolbycustomer.com, and nothing else.")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(String(localized: "Where to find a serial number")) {
                    NSWorkspace.shared.open(DolbyCertificates.serialGuideURL)
                }
                .buttonStyle(.link)
                .fixedSize()
                Button(String(localized: "Open the Page in a Browser")) {
                    NSWorkspace.shared.open(DolbyCertificates.pageURL)
                }
                .buttonStyle(.link)
                .fixedSize()
            }
            .font(.caption).foregroundStyle(.secondary)

            resultList

            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            ForEach(Array(failures.enumerated()), id: \.offset) { _, failure in
                Text(verbatim: "· \(failure.file) — \(failure.reason)")
                    .font(.caption2).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if working != nil {
                    ProgressView().controlSize(.small)
                    Text(working == .lookingUp ? String(localized: "Asking Dolby's certificate site…")
                                               : String(localized: "Fetching the certificates…"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(String(localized: "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                let countText = "\(chosen.count)"
                Button(chosen.count == 1 ? String(localized: "Add 1 Certificate")
                                         : String(localized: "Add \(countText) Certificates")) { add() }
                    .keyboardShortcut(results.isEmpty ? nil : .defaultAction)
                    .disabled(chosen.isEmpty || working != nil)
            }
        }
        .padding()
        .frame(width: 620, height: 520)
    }

    // MARK: The answer

    @ViewBuilder
    private var resultList: some View {
        if results.isEmpty {
            // Room kept for the answer, so the sheet does not jump when it comes.
            RoundedRectangle(cornerRadius: 6)
                .fill(Color(nsColor: .textBackgroundColor))
                .overlay {
                    Text("What Dolby's site holds for each number is listed here before anything is added.")
                        .font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).padding()
                }
                .frame(maxHeight: .infinity)
        } else {
            List {
                ForEach(results) { result in
                    Section {
                        if !result.isFound {
                            Label(String(localized: "No certificate under this serial number."),
                                  systemImage: "xmark.circle")
                                .font(.callout).foregroundStyle(.red)
                        }
                        if result.isAmbiguous {
                            Label(String(localized: "Two products carry this number. Tick the one the cinema has."),
                                  systemImage: "questionmark.circle")
                                .font(.caption).foregroundStyle(.orange)
                        }
                        ForEach(result.offers) { offer in
                            offerRow(offer)
                        }
                    } header: {
                        let serialText = result.serial
                        Text("Serial number \(serialText)")
                    }
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .frame(maxHeight: .infinity)
        }
    }

    private func offerRow(_ offer: DolbyCertificates.Offer) -> some View {
        Toggle(isOn: Binding(
            get: { ticked.contains(offer.id) },
            set: { on in if on { ticked.insert(offer.id) } else { ticked.remove(offer.id) } })) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(verbatim: offer.product).font(.callout.weight(.medium))
                    Text(verbatim: offer.fileName)
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                if offer.flavour == .interop {
                    Text("The MPEG Interop certificate. A KDM is addressed to the SMPTE one; take this only if the cinema asks for it.")
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if offer.isLaterVersion {
                    Text("Reissued: Dolby holds a later certificate for this unit, which replaces the one first made for it.")
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .disabled(working != nil)
    }

    // MARK: Doing it

    private func lookUp() {
        let wanted = serials
        guard !wanted.isEmpty, working == nil else { return }
        working = .lookingUp
        problem = nil
        failures = []
        Task {
            defer { working = nil }
            do {
                let found = try await DolbyCertificates.lookup(serials: wanted)
                results = found
                ticked = found.reduce(into: Set<String>()) { $0.formUnion($1.preselected) }
            } catch {
                results = []
                ticked = []
                problem = Self.describe(error)
            }
        }
    }

    private func add() {
        let offers = chosen
        guard !offers.isEmpty, working == nil else { return }
        working = .fetching
        problem = nil
        failures = []
        Task {
            defer { working = nil }
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("AlphaDCP-Dolby-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let fetched = await DolbyCertificates.fetch(offers, into: folder)
            var files: [URL] = []
            var failed: [(file: String, reason: String)] = []
            for item in fetched {
                switch item.result {
                case .success(let file): files.append(file)
                case .failure(let error): failed.append((item.offer.fileName, Self.describe(error)))
                }
            }
            var report = KeyLibraryStore.ImportReport()
            if !files.isEmpty {
                do {
                    report = try store.addCertificates(files, to: siteID)
                } catch {
                    problem = error.localizedDescription
                    return
                }
            }
            if failed.isEmpty {
                onDone(report)
                dismiss()
            } else {
                // What did arrive is in the book; what did not stays ticked,
                // with its reason, to be tried again.
                failures = failed
                let arrived = Set(fetched.compactMap { item -> String? in
                    if case .success = item.result { return item.offer.id }
                    return nil
                })
                ticked.subtract(arrived)
                onDone(report)
            }
        }
    }

    /// An error as a sentence. A machine that is offline says so in the
    /// system's own words, which name the cause better than ours would.
    private static func describe(_ error: Error) -> String {
        if let known = error as? DolbyCertificates.LookupError {
            return known.errorDescription ?? "\(known)"
        }
        let reason = error.localizedDescription
        return String(localized: "Dolby's certificate site could not be reached: \(reason)")
    }
}
