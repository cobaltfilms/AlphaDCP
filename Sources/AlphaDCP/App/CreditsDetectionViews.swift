import SwiftUI
import AlphaSubCore
import AlphaSubDCPNaming
import AlphaDCPKit

// MARK: - Credits detection: the sheet and the review
//
// The sheet only asks what to detect and where to look, then closes. The run
// and its results live in the Markers tab itself, not in a modal: checking a
// proposal means going to its frame and looking around it, which a sheet
// would block.

enum MarkerTimebase {
    /// Composition timecode at the composition's edit rate, as every marker
    /// view shows it.
    static func timecode(frame: Int, editRate: Double) -> String {
        Timecode(totalFrames: Int64(frame), frameRate: .closest(to: editRate)).smpteString
    }
}

struct CreditsDetectionSheet: View {
    /// Whether ContentKind is "feature", which makes FFEC and FFMC required.
    let isFeature: Bool
    let onStart: (CreditsDetectionOptions, Double, Double) -> Void

    @Environment(\.dismiss) private var dismiss
    @AppStorage("creditsDetection.endStarts") private var endStarts = true
    @AppStorage("creditsDetection.endEnds") private var endEnds = false
    @AppStorage("creditsDetection.titles") private var titles = false
    @AppStorage("creditsDetection.tailMinutes") private var tailMinutes = 15
    @AppStorage("creditsDetection.headMinutes") private var headMinutes = 10

    private var options: CreditsDetectionOptions {
        var o: CreditsDetectionOptions = []
        if endStarts { o.insert(.endCreditStarts) }
        if endEnds { o.insert(.endCreditEnds) }
        if titles { o.insert(.titleCredits) }
        return o
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Toggle(isOn: $endStarts) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Start of the end credits — FFEC and FFMC")
                            Text(isFeature
                                 ? "Required for a feature by RDD 52 §8.5."
                                 : "Not required: this composition's ContentKind is not feature.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Toggle(isOn: $endEnds) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("End of the end credits — LFEC and LFMC")
                            Text("LFEC is the last frame of the credit cards; LFMC the last frame of the roll.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Toggle(isOn: $titles) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Opening title credits — FFTC and LFTC")
                            Text("Text over picture is easily a sign or a logo: these are proposed unticked, for you to check.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Detect")
                }

                Section {
                    Stepper(value: $tailMinutes, in: 5...60, step: 5) {
                        Text("End credits: the last \(tailMinutes) minutes, or a fifth of the composition if longer")
                    }
                    .disabled(!endStarts && !endEnds)
                    Stepper(value: $headMinutes, in: 2...30, step: 1) {
                        Text("Title credits: the first \(headMinutes) minutes")
                    }
                    .disabled(!titles)
                } header: {
                    Text("Where to look")
                } footer: {
                    Text("Reads the picture and, where there is sound, listens for dialogue and music. Nothing is placed until you have checked the proposals in the Markers tab.")
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Detect") {
                    onStart(options, Double(tailMinutes), Double(headMinutes))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(options.isEmpty)
            }
            .padding()
        }
        .frame(width: 480)
    }
}

/// The Markers tab's credits sections: start a run, follow it, and tick what
/// it found into the film.
///
/// A tick is a marker in the project, and it is read FROM the project: a row
/// is ticked when the marker it placed is still there. So ⌘Z unticks, and a
/// marker deleted from the list below unticks its proposal, without this view
/// keeping a second copy of the truth.
struct DetectedCreditsSection: View {
    @ObservedObject var store: CreditsDetectionStore
    let editRate: Double
    /// The composition's markers, live.
    let markers: [(reelIndex: Int, marker: DCPMarker)]
    let onDetect: () -> Void
    /// Place (or move) each label's marker; one undo step for the lot.
    let onSet: ([CreditsPlacement]) -> [(placed: UUID?, displaced: CreditsDisplaced)]
    /// Take placed markers out and put back what they displaced.
    let onUnset: ([(id: UUID, displaced: CreditsDisplaced)]) -> Void
    let onSeek: (Int) -> Void

    var body: some View {
        Group {
            Section {
                Text("Finds the end credits — and, if you ask, the opening titles — in the picture, and proposes markers for you to check before anything is placed.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if store.isRunning {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: store.progress) {
                            Text(verbatim: stageText)
                                .font(.caption)
                        }
                        Button("Cancel Detection") { store.cancel() }
                    }
                } else {
                    Button("Detect Credits…", action: onDetect)
                }
                if case .failed(let message) = store.phase {
                    Label {
                        Text(verbatim: message)
                    } icon: {
                        Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                    }
                    .font(.callout)
                }
            } header: {
                Text("Detect Credits")
            }

            if store.phase == .finished {
                Section {
                    if store.rows.isEmpty {
                        Text("Nothing to propose.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(store.rows) { row in
                        proposalRow(row)
                    }
                    ForEach(Array(store.notes.enumerated()), id: \.offset) { _, note in
                        Label {
                            Text(verbatim: CreditsText.note(note))
                        } icon: {
                            Image(systemName: "info.circle").foregroundStyle(.secondary)
                        }
                        .font(.caption)
                    }
                    if !store.rows.isEmpty {
                        HStack {
                            Spacer()
                            Button("Clear List") { store.clear() }
                        }
                    }
                } header: {
                    Text("Detected Credits")
                } footer: {
                    Text(store.usedSound
                         ? "Ticking a proposal places its marker at that frame; unticking takes it out and puts back any marker it replaced. Found from the picture, with the sound's dialogue and music."
                         : "Ticking a proposal places its marker at that frame; unticking takes it out and puts back any marker it replaced. Found from the picture alone.")
                }
            }
        }
        // The confident proposals go straight into the film when the run is
        // over — or when the tab next appears, if it was elsewhere then.
        .onChange(of: store.phase) { _, phase in
            if phase == .finished { placePending() }
        }
        .onAppear(perform: placePending)
    }

    private var stageText: String {
        guard case .running(let stage) = store.phase else { return "" }
        return CreditsText.stage(stage)
    }

    // MARK: Placing

    private func isPlaced(_ row: CreditsDetectionStore.Row) -> Bool {
        guard let id = row.placedMarkerID else { return false }
        return markers.contains { $0.marker.id == id }
    }

    private func placePending() {
        let pending = store.takePending(skipping: Set(markers.map(\.marker.label)))
        let placements = pending.compactMap { row in store.placement(for: row).map { (row.id, $0) } }
        guard !placements.isEmpty else { return }
        let results = onSet(placements.map(\.1))
        for (item, result) in zip(placements, results) {
            store.recordPlaced(item.0, marker: result.placed, displaced: result.displaced)
        }
    }

    private func setPlaced(_ id: UUID, _ on: Bool) {
        guard let row = store.row(id) else { return }
        if on {
            guard let placement = store.placement(for: row), let result = onSet([placement]).first else { return }
            store.recordPlaced(id, marker: result.placed, displaced: result.displaced)
        } else {
            if let marker = row.placedMarkerID { onUnset([(marker, row.displaced)]) }
            store.recordUnplaced(id)
        }
    }

    /// Move the proposal a frame; a placed one takes its marker with it.
    private func nudge(_ id: UUID, by delta: Int) {
        guard let frame = store.nudge(id, by: delta), let row = store.row(id) else { return }
        onSeek(frame)
        if isPlaced(row), let placement = store.placement(for: row), let result = onSet([placement]).first {
            store.recordPlaced(id, marker: result.placed)
        }
    }

    // MARK: Row

    private func proposalRow(_ row: CreditsDetectionStore.Row) -> some View {
        let placed = isPlaced(row)
        let other = placed ? nil : markers.first { $0.marker.label == row.label }
        return HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: Binding(get: { placed }, set: { setPlaced(row.id, $0) }))
                .labelsHidden()
            if let image = row.proposal.thumbnail?.grayImage() {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 96)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: row.label.rawValue)
                        .font(.headline)
                        .foregroundStyle(DCPPalette.marker)
                    Text(verbatim: row.label.displayName)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 4) {
                    Text(verbatim: MarkerTimebase.timecode(frame: row.frame, editRate: editRate))
                        .fontWeight(.medium)
                    if let place = store.placement(for: row) {
                        let offset = place.offset
                        Text("· reel \(place.reel + 1), offset \(offset)")
                    }
                    if row.frame != row.proposal.compositionFrame {
                        Text("· moved \(row.frame - row.proposal.compositionFrame) frames")
                    }
                }
                .font(.caption.monospacedDigit())
                Text(verbatim: CreditsText.reason(row.proposal.reason))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let other {
                    let name = row.label.rawValue
                    let when = MarkerTimebase.timecode(
                        frame: store.compositionFrame(reel: other.reelIndex, offset: other.marker.offsetEditUnits),
                        editRate: editRate)
                    Text("\(name) is already placed at \(when): tick to move it here.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Text("Confidence \(row.proposal.confidence.formatted(.percent.precision(.fractionLength(0))))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 4)
            VStack(spacing: 4) {
                Button { onSeek(row.frame) } label: {
                    Image(systemName: "arrow.right.circle")
                }
                .buttonStyle(.borderless)
                .help(String(localized: "Go to this frame"))
                // Nudging shows the frame it lands on: a frame you cannot see
                // is not a frame you have checked.
                Stepper("", onIncrement: { nudge(row.id, by: 1) }, onDecrement: { nudge(row.id, by: -1) })
                    .labelsHidden()
            }
        }
    }
}

/// Sentences for what the Kit reports in values.
enum CreditsText {
    static func stage(_ stage: CreditsProgress.Stage) -> String {
        switch stage {
        case .endCredits: return String(localized: "Looking for the end credits…")
        case .titleCredits: return String(localized: "Looking for the opening titles…")
        case .refining: return String(localized: "Finding each marker's frame…")
        }
    }

    static func reason(_ reason: CreditsReason) -> String {
        switch reason {
        case .cutToCredits:
            return String(localized: "First frame after the cut into the credits.")
        case .outOfBlack:
            return String(localized: "First frame out of black — where the fade starts.")
        case .cutFromCredits:
            return String(localized: "Last frame before the cut away from the credits.")
        case .intoBlack:
            return String(localized: "Last frame before black.")
        case .rollStarts(let secondsPerScreen):
            if let secondsPerScreen {
                let seconds = secondsPerScreen.formatted(.number.precision(.fractionLength(0...1)))
                return String(localized: "First frame of the roll, which climbs one screen height every \(seconds) s.")
            }
            return String(localized: "First frame of the roll.")
        case .rollStops:
            return String(localized: "Last frame the roll moves.")
        case .beforeRoll:
            return String(localized: "Last frame before the roll starts — the end of the cards.")
        case .textAppears:
            return String(localized: "No clear cut or fade here: the first frame text was found on. Check it.")
        case .textDisappears:
            return String(localized: "No clear cut or fade here: the last frame text was found on. Check it.")
        case .sameAs(let label):
            let name = label.rawValue
            return String(localized: "No separate credits of this kind: the same frame as \(name), as RDD 52 allows. Check that none were missed.")
        }
    }

    static func note(_ note: CreditsNote) -> String {
        switch note {
        case .reelSkipped(let skippedReel, let issue):
            let why: String
            switch issue {
            case .noPicture: why = String(localized: "it has no picture")
            case .sourceMissing: why = String(localized: "its linked video is missing from Assets")
            case .keyMissing: why = String(localized: "it is encrypted and its content key is not loaded")
            case .decoderMissing: why = String(localized: "the JPEG 2000 decoder is missing")
            case .unreadable(let detail): why = detail
            }
            return String(localized: "Reel \(skippedReel) was not scanned: \(why).")
        case .soundUnavailable(let detail):
            if let detail {
                return String(localized: "The sound could not be listened to (\(detail)); the picture decided alone.")
            }
            return String(localized: "The sound was not used.")
        case .noEndCredits:
            return String(localized: "No end credits were found. Widen the window, or place FFEC and FFMC by hand.")
        case .noTitleCredits:
            return String(localized: "No opening title credits were found.")
        case .windowLimited:
            return String(localized: "The credits reach the start of the widest window scanned (two fifths of the composition), so they may begin earlier.")
        }
    }
}
