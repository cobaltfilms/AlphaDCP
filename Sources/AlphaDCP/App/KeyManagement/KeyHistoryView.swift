import SwiftUI
import AppKit
import AlphaDCPKit

// MARK: - What has been issued
//
// Every KDM and DKDM issued from here, newest first, with its window and
// whether its email went out. The two questions this answers are the ones a
// distributor rings about: "did the Prisma get its keys for Friday?" and
// "the run is extended — send them again". The second is one button: same
// key source, same screens, same length, starting now.

struct KeyHistoryView: View {
    @ObservedObject var keys: KeyManagementModel
    @ObservedObject var store: KeyLibraryStore

    init(keys: KeyManagementModel) {
        self.keys = keys
        self.store = keys.store
    }

    @State private var selection: Set<UUID> = []
    @State private var search = ""
    @State private var sortOrder = [KeyPathComparator(\IssuedKeyRecord.issued, order: .reverse)]

    private var rows: [IssuedKeyRecord] {
        let query = search.trimmingCharacters(in: .whitespaces)
        let filtered = query.isEmpty ? store.library.history : store.library.history.filter {
            $0.contentTitle.localizedCaseInsensitiveContains(query)
                || $0.siteName.localizedCaseInsensitiveContains(query)
                || $0.deviceName.localizedCaseInsensitiveContains(query)
        }
        return filtered.sorted(using: sortOrder)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField(String(localized: "Search by film, cinema or screen"), text: $search)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 320)
                Spacer()
                Button(String(localized: "Show in Finder")) { reveal(selection) }
                    .disabled(selection.isEmpty)
                Button(String(localized: "Issue Again…")) { issueAgain(selection) }
                    .disabled(selection.isEmpty)
                    .help(String(localized: "Same key source, same recipients, same length of window — starting now."))
            }
            .padding(8)
            Divider()
            table
        }
    }

    private var table: some View {
        Table(rows, selection: $selection, sortOrder: $sortOrder) {
            TableColumn(String(localized: "Issued"), value: \.issued) { record in
                Text(verbatim: KeyManagementModel.dayFormatter.string(from: record.issued))
            }
            .width(min: 110, ideal: 130)
            TableColumn(String(localized: "Type")) { record in
                Text(verbatim: record.kind == .kdm ? "KDM" : "DKDM")
            }
            .width(50)
            TableColumn(String(localized: "Film"), value: \.contentTitle)
            TableColumn(String(localized: "Recipient"), value: \.siteName) { record in
                Text(verbatim: "\(record.siteName) — \(record.deviceName)")
            }
            TableColumn(String(localized: "Valid"), value: \.notAfter) { record in
                let (text, colour) = status(record)
                Text(verbatim: KeyManagementModel.windowText(record.notBefore, record.notAfter))
                    .foregroundStyle(colour)
                    .help(text)
            }
            .width(min: 200, ideal: 260)
            TableColumn(String(localized: "Emailed")) { record in
                if let emailed = record.emailed {
                    Image(systemName: "envelope.fill").foregroundStyle(.secondary)
                        .help(KeyManagementModel.dayFormatter.string(from: emailed))
                }
            }
            .width(60)
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            Button(String(localized: "Show in Finder")) { reveal(ids) }
            Button(String(localized: "Issue Again…")) { issueAgain(ids) }
            Divider()
            Button(String(localized: "Remove from History")) { try? store.removeHistory(ids) }
        } primaryAction: { ids in
            reveal(ids)
        }
    }

    private func status(_ record: IssuedKeyRecord) -> (String, Color) {
        let now = Date()
        if now < record.notBefore { return (String(localized: "not yet valid"), .orange) }
        if now >= record.notAfter { return (String(localized: "expired"), .secondary) }
        return (String(localized: "valid"), .primary)
    }

    private func reveal(_ ids: Set<UUID>) {
        let files = store.library.history.filter { ids.contains($0.id) }
            .flatMap(\.files).map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        if !files.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(files) }
    }

    /// Fills the issue page from the chosen records: their key source (the
    /// first one's — a repeat is for one film), every address-book device among
    /// them, and the window length of the first.
    private func issueAgain(_ ids: Set<UUID>) {
        let records = store.library.history.filter { ids.contains($0.id) }
            .sorted { $0.issued > $1.issued }
        guard let first = records.first else { return }
        var source: KeyManagementModel.KeySourceRef?
        if let dkdm = store.library.receivedDKDMs.first(where: { store.fileURL(for: $0).path == first.sourcePath }) {
            source = .dkdm(dkdm.id)
        } else if let path = first.sourcePath, FileManager.default.fileExists(atPath: path) {
            source = .digest(URL(fileURLWithPath: path))
        }
        // The history is shared: the record may be another station's, issued
        // from a DKDM addressed to ITS signer. The issue page is filled all
        // the same — recipients, length — but not with a source that can
        // only fail, and it says why.
        let notice = keys.refusal(for: source)
        if notice != nil { source = nil }
        keys.issue(.init(source: source, kind: first.kind,
                         deviceIDs: Set(records.filter { $0.contentTitle == first.contentTitle }
                                            .compactMap(\.deviceID)),
                         duration: first.notAfter.timeIntervalSince(first.notBefore),
                         notice: notice))
    }
}
