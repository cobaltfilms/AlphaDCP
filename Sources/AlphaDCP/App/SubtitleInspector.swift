import SwiftUI
import AlphaSubCore
import AlphaDCPKit

// MARK: - Floating subtitle inspector (easyDCP Player parity)
//
// A self-contained cue browser for one subtitle source of the project:
// header with collapse chevron + close, a search field, a Tracks menu, and a
// sortable Text / Duration / Time In / Time Out table. All timecodes are
// SMPTE HH:MM:SS:FF at the composition edit rate via `Timecode` — nothing is
// formatted by hand.
//
// The view is deliberately store-free: the host passes the source list and a
// `cuesForSource` lookup, so this panel never reaches into `DCPProjectStore`.
// The host is also responsible for presenting it (floating panel, `.inspector`
// column, or drawer) and for the toggle that shows/hides it — `onClose` only
// reports the user's intent to hide.

struct SubtitleInspector: View {

    /// The project's subtitle sources, in track order.
    let sources: [DCPSubtitleSource]

    /// Cue lookup owned by the host (it reads the store's tracks). Returns
    /// the cues of the source with the given ID, composition-timeline order.
    let cuesForSource: (UUID) -> [Subtitle]
    /// How far this source's cue times sit from composition time.
    ///
    /// A DCP subtitle asset is normally reel-local — ST 428-7 makes every
    /// reel's `StartTime` zero — so a reel-2 cue reading 00:00:46:00 is at
    /// 00:00:56:00 in the composition when reel 1 runs ten seconds. The rows
    /// keep showing the asset's own times, which is what the XML contains and
    /// what AlphaSUB shows; only the seek is translated.
    var compositionOffset: (UUID) -> Double = { _ in 0 }

    /// Composition edit rate — every displayed timecode is rendered on this
    /// frame grid, regardless of the rate the cues were authored at.
    let frameRate: FrameRate

    /// Which source the table shows. Persisted by the host.
    @Binding var selectedSourceID: UUID?

    /// The track under the playhead, resolved by the host.
    ///
    /// Nil when nothing is playing or no track covers that moment. When set,
    /// the inspector follows it: with several language versions in a package,
    /// asking which track you meant is a question the playhead has already
    /// answered.
    var sourceAtPlayhead: UUID? = nil
    /// Off when the user has explicitly picked a track from the Tracks menu —
    /// a manual choice must not be overridden a moment later by the playhead.
    @State private var followsPlayhead = true

    /// Called with the cue's time-in in seconds when the user selects a row,
    /// so the player jumps there.
    let onSeek: (Double) -> Void


    /// Called when the user clicks the header's close button.
    /// Nil when the panel has no close affordance of its own — as a tab it is
    /// dismissed by switching tabs, and as a detached window by closing the
    /// window. A close button in either case would be a second, conflicting
    /// way to make it disappear.
    var onClose: (() -> Void)? = nil

    @State private var searchText = ""
    @State private var isCollapsed = false
    @State private var sortOrder = [KeyPathComparator(\Row.timeInSeconds)]
    @State private var selection: Row.ID?

    // MARK: Row model

    /// One table row. Strings for the three time columns are pre-rendered at
    /// `frameRate`; sorting rides on the raw Double values so it stays correct
    /// past the one-hour mark (where string sort would not).
    struct Row: Identifiable, Hashable {
        let id: UUID
        /// The cue's `SpotNumber` — the "subtitle region number" a lab quotes
        /// when it reports a problem with one cue. Falls back to the cue's
        /// position in the track for a source that carries no numbering.
        let spotNumber: Int
        /// True when the number is the cue's own, not a fallback position.
        let hasSpotNumber: Bool
        /// Cue text with line breaks replaced by a visible separator, and
        /// inline styling shown as tags so an italicised word is visible in a
        /// table that can only draw one font.
        let text: String
        /// Original multiline text with its tags, shown in the row tooltip.
        let fullText: String
        /// The same text without tags. Searching is done against this: a query
        /// for "keep your" must still match a cue whose middle word is
        /// italic, and the tags are display, not content.
        let plainText: String
        let durationSeconds: Double
        /// The asset's own time-in, as written in the XML — what the row
        /// displays and sorts by.
        let timeInSeconds: Double
        let timeOutSeconds: Double
        /// Where the player has to go to land on this cue. Equal to
        /// `timeInSeconds` for a composition-time asset, one reel later for a
        /// reel-local one.
        let seekSeconds: Double
        let durationString: String
        let timeInString: String
        let timeOutString: String
    }

    // MARK: Derived data

    private var selectedSource: DCPSubtitleSource? {
        sources.first { $0.id == selectedSourceID }
    }

    private var allRows: [Row] {
        guard let id = selectedSourceID else { return [] }
        return Self.makeRows(cues: cuesForSource(id), frameRate: frameRate,
                             compositionOffset: compositionOffset(id))
    }

    private var visibleRows: [Row] {
        Self.filterAndSort(rows: allRows, searchText: searchText, sortOrder: sortOrder)
    }

    // MARK: Row building and filtering (pure, unit-tested)

    /// Build the table rows for a set of cues, pre-rendering the three time
    /// columns at `frameRate`. Sorting rides on the raw Double values so it
    /// stays correct past the one-hour mark (where string sort would not).
    static func makeRows(cues: [Subtitle], frameRate: FrameRate,
                         compositionOffset: Double = 0) -> [Row] {
        cues.enumerated().map { index, cue in
            let timeIn = Timecode.fromSeconds(cue.startTime.seconds,
                                              frameRate: frameRate,
                                              rounding: .nearest)
            let timeOut = Timecode.fromSeconds(cue.endTime.seconds,
                                               frameRate: frameRate,
                                               rounding: .nearest)
            let duration = Timecode.fromSeconds(cue.durationSeconds,
                                                frameRate: frameRate,
                                                rounding: .nearest)
            let full = InlineStyling.markup(of: cue.textBlocks)
            return Row(id: cue.id,
                       spotNumber: cue.spotNumber ?? (index + 1),
                       hasSpotNumber: cue.spotNumber != nil,
                       text: full.components(separatedBy: .newlines)
                                 .joined(separator: " ⏎ "),
                       fullText: full,
                       plainText: cue.plainText,
                       durationSeconds: cue.durationSeconds,
                       timeInSeconds: cue.startTime.seconds,
                       timeOutSeconds: cue.endTime.seconds,
                       seekSeconds: cue.startTime.seconds + compositionOffset,
                       durationString: duration.durationString,
                       timeInString: timeIn.smpteString,
                       timeOutString: timeOut.smpteString)
        }
    }

    /// Filter by the search field and apply the table's sort order.
    /// A whitespace-only query is no query at all; matching is case- AND
    /// diacritic-insensitive (`localizedStandardContains`).
    static func filterAndSort(rows: [Row], searchText: String,
                              sortOrder: [KeyPathComparator<Row>]) -> [Row] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = query.isEmpty
            ? rows
            : rows.filter { $0.plainText.localizedStandardContains(query) }
        return filtered.sorted(using: sortOrder)
    }

    // MARK: View

    var body: some View {
        VStack(spacing: 0) {
            header
            if !isCollapsed {
                Divider()
                bodyContent
            }
        }
        .frame(minWidth: 420, idealWidth: 560)
        .onAppear(perform: ensureValidSelection)
        .onChange(of: sources) { ensureValidSelection() }
        .onChange(of: sourceAtPlayhead) { ensureValidSelection() }
        .onChange(of: selection) {
            guard let selection,
                  let row = allRows.first(where: { $0.id == selection }) else { return }
            onSeek(row.seekSeconds)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button {
                isCollapsed.toggle()
            } label: {
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 14)
            }
            .buttonStyle(.plain)
            .help(Text(isCollapsed ? "Expand" : "Collapse"))

            Text("Subtitle Inspector")
                .font(.headline)

            Spacer()

            if let onClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(Text("Close"))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    @ViewBuilder
    private var bodyContent: some View {
        if sources.isEmpty {
            ContentUnavailableView {
                Label("No Subtitle Tracks", systemImage: "text.append")
            } description: {
                Text("This project has no subtitle sources yet.")
            }
            .frame(minHeight: 220)
        } else {
            VStack(spacing: 8) {
                controls
                tableArea
            }
            .padding(10)
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            TextField(text: $searchText, prompt: Text("Search")) {
                Text("Search")
            }
            .textFieldStyle(.roundedBorder)

            Menu {
                // Following the playhead is the default and is offered back
                // explicitly, so a user who picked a track by hand can return
                // to it without having to guess how.
                Button {
                    followsPlayhead = true
                    ensureValidSelection()
                } label: {
                    if followsPlayhead {
                        Label("Follow Playhead", systemImage: "checkmark")
                    } else {
                        Text("Follow Playhead")
                    }
                }
                Divider()
                ForEach(sources) { source in
                    Button {
                        followsPlayhead = false
                        selectedSourceID = source.id
                    } label: {
                        if source.id == selectedSourceID {
                            Label(trackLabel(for: source), systemImage: "checkmark")
                        } else {
                            Text(verbatim: trackLabel(for: source))
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text("Tracks")
                        .foregroundStyle(.secondary)
                    if let selectedSource {
                        Text(verbatim: trackLabel(for: selectedSource))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: 200)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    @ViewBuilder
    private var tableArea: some View {
        if allRows.isEmpty {
            ContentUnavailableView {
                Label("No Cues", systemImage: "text.quote")
            } description: {
                Text("This track contains no cues.")
            }
            .frame(minHeight: 220)
        } else if visibleRows.isEmpty {
            ContentUnavailableView {
                Label("No Results", systemImage: "magnifyingglass")
            } description: {
                Text("No cues match “\(searchText)”.")
            }
            .frame(minHeight: 220)
        } else {
            // Text plus three timecode columns need ~500 pt before anything
            // has to truncate. Docked in a ~320 pt sidebar the table clipped
            // at both ends — you could reach neither the text nor Time Out —
            // so below that width it becomes a compact list instead. Sideways
            // scrolling in a sidebar would technically work and would be
            // miserable to use.
            GeometryReader { geometry in
                if geometry.size.width >= 500 {
                    fullTable
                } else {
                    compactList
                }
            }
            .frame(minHeight: 220)
        }
    }

    /// The full four-column table, for a detached window or a wide pane.
    @ViewBuilder
    private var fullTable: some View {
        Table(visibleRows, selection: $selection, sortOrder: $sortOrder) {
            TableColumn(Text("#"), value: \.spotNumber) { row in
                Text(verbatim: String(row.spotNumber))
                    .monospacedDigit()
                    // A fallback position is not the file's own numbering, and
                    // must not read as though it were.
                    .foregroundStyle(row.hasSpotNumber ? .primary : .secondary)
                    .help(row.hasSpotNumber
                          ? Text("Subtitle region number (SpotNumber) from the DCP")
                          : Text("Position in the track — this source carries no region numbers"))
            }
            .width(min: 44, ideal: 52)
            TableColumn(Text("Text"), value: \.text) { row in
                Text(verbatim: row.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(row.fullText)
            }
            .width(min: 160, ideal: 320)
            TableColumn(Text("Duration"), value: \.durationSeconds) { row in
                Text(verbatim: row.durationString).monospacedDigit()
            }
            .width(min: 70, ideal: 80)
            TableColumn(Text("Time In"), value: \.timeInSeconds) { row in
                Text(verbatim: row.timeInString).monospacedDigit()
            }
            .width(min: 80, ideal: 90)
            TableColumn(Text("Time Out"), value: \.timeOutSeconds) { row in
                Text(verbatim: row.timeOutString).monospacedDigit()
            }
            .width(min: 80, ideal: 90)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
    }

    /// Two lines per cue for a narrow pane: the text, then in → out with the
    /// duration. Nothing is lost — the same facts, stacked instead of spread —
    /// and every one of them stays reachable without scrolling sideways.
    @ViewBuilder
    private var compactList: some View {
        List(visibleRows, selection: $selection) { row in
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.text)
                    .lineLimit(2)
                    .help(row.fullText)
                HStack(spacing: 6) {
                    Text(verbatim: "#\(row.spotNumber)")
                        .foregroundStyle(row.hasSpotNumber ? .secondary : .tertiary)
                    Text(verbatim: row.timeInString)
                    Image(systemName: "arrow.right")
                        .font(.system(size: 8))
                        .foregroundStyle(.tertiary)
                    Text(verbatim: row.timeOutString)
                    Spacer()
                    Text(verbatim: row.durationString)
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            .padding(.vertical, 1)
            .contentShape(Rectangle())
            .onTapGesture { onSeek(row.seekSeconds) }
        }
        .listStyle(.inset(alternatesRowBackgrounds: true))
    }

    // MARK: Helpers

    private func trackLabel(for source: DCPSubtitleSource) -> String {
        source.language.isEmpty ? source.name : "\(source.name) (\(source.language))"
    }

    /// The Tracks menu must never point at a source that no longer exists:
    /// fall back to the first source (or nil when there are none).
    private func ensureValidSelection() {
        guard !sources.isEmpty else {
            selectedSourceID = nil
            return
        }
        if followsPlayhead, let atPlayhead = sourceAtPlayhead,
           sources.contains(where: { $0.id == atPlayhead }) {
            selectedSourceID = atPlayhead
            return
        }
        if selectedSource == nil {
            selectedSourceID = sources.first?.id
        }
    }
}
