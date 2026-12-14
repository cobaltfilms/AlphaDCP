import Foundation
import AlphaSubDCPRead
import AlphaSubDCPNaming
import AlphaSubVideo
import AlphaDCPKit

// MARK: - Credits detection, for the Markers tab (1.3.0)
//
// Runs CreditsAnalyzer over the open composition and holds what it proposes.
// Owned by the model rather than by a view, so a Markers tab torn off into its
// own window, or closed and reopened, finds the run still going — but not
// @Published on the model: a progress bar that redrew the whole window every
// percent is the reason TimelineWaveformStore is a separate object too.
//
// A ticked proposal IS a marker in the film (Paul, 2026-09-13: "enabling them
// should place the marker at its position in the movie"). This store only
// remembers which marker each proposal put there and what it displaced; the
// project holds the markers, so undo, the timeline and the marker list all
// see the same thing. Nothing here is persisted: the list is thrown away
// with its proposals, and the markers stay.

typealias CreditsPlacement = (label: DCPMarkerLabel, reel: Int, offset: Int)
typealias CreditsDisplaced = [(reel: Int, marker: DCPMarker)]

@MainActor
final class CreditsDetectionStore: ObservableObject {

    struct Row: Identifiable {
        let proposal: CreditsProposal
        /// The frame the marker goes on — the proposal's, or where it was nudged.
        var frame: Int
        /// Placed as soon as the run is over: confident, and not a title credit.
        var wantsPlacement: Bool
        /// The marker this proposal put in the project, and the marker(s) of
        /// the same label it took out, to put back when it is unticked.
        var placedMarkerID: UUID?
        var displaced: CreditsDisplaced = []
        var id: UUID { proposal.id }
        var label: DCPMarkerLabel { proposal.label }
    }

    enum Phase: Equatable {
        case idle
        case running(CreditsProgress.Stage)
        case finished
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var progress: Double = 0
    @Published private(set) var rows: [Row] = []
    @Published private(set) var notes: [CreditsNote] = []
    @Published private(set) var usedSound = false

    /// Which composition, cut which way, the rows describe.
    private(set) var identity: String?
    private var reelDurations: [Int] = []
    private var task: Task<Void, Never>?
    private var flag: ShotChangeCancellationFlag?
    /// Bumped by every start and cancel, so a run that finishes after it was
    /// superseded cannot write its results over the newer state.
    private var generation = 0

    nonisolated init() {}

    var isRunning: Bool {
        if case .running = phase { return true }
        return false
    }

    /// What a composition's picture timeline is. Reel lengths and what plays
    /// in them: re-timing a reel moves every frame after it, so proposals for
    /// the old timing must not be placed on the new one.
    static func identity(of composition: DCPComposition) -> String {
        var parts = [composition.uuid.uuidString]
        for reel in composition.reels {
            parts.append(reel.picture?.uuid.uuidString ?? "-")
            parts.append(reel.picture?.sourceTrackID?.uuidString ?? "-")
            parts.append(String(reel.picture?.entryPoint ?? 0))
            parts.append(String(reel.durationEditUnits))
        }
        return parts.joined(separator: "|")
    }

    // MARK: Running

    func start(options: CreditsDetectionOptions, tailMinutes: Double, headMinutes: Double,
               composition: DCPComposition, project: DCPProject, contentKeys: [UUID: Data]) {
        cancel()
        generation += 1
        let run = generation
        let flag = ShotChangeCancellationFlag()
        self.flag = flag
        identity = Self.identity(of: composition)
        reelDurations = composition.reels.map(\.durationEditUnits)
        rows = []
        notes = []
        usedSound = false
        progress = 0
        phase = .running(.endCredits)

        let durations = reelDurations
        let fps = composition.editRate
        let sources = project.pictureSources ?? []
        let request = CreditsDetectionRequest(options: options, tailMinutes: tailMinutes, headMinutes: headMinutes)
        let preselect = request.tuning.preselectConfidence

        task = Task.detached(priority: .utility) { [weak self] in
            let reader = CompositionPictureReader(composition: composition, pictureSources: sources,
                                                  contentKeys: contentKeys)
            let analyzer = CreditsAnalyzer(
                source: reader,
                sound: { range in
                    // Linked sound is heard through its playback preview, the
                    // way the timeline's waveform hears it.
                    let playable = try DCPSourcePreview.playable(composition, project: project)
                    return try CreditsSoundAnalyzer.profile(of: playable, frames: range,
                                                            contentKeys: contentKeys,
                                                            isCancelled: { flag.isCancelled })
                },
                reelDurations: durations, fps: fps)
            // Whole percents only: hopping to the main actor for every sample
            // would cost more than the analysis.
            let gate = PercentGate()
            do {
                let result = try await analyzer.run(request, progress: { p in
                    guard gate.pass(p.fraction) else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == run else { return }
                        self.progress = p.fraction
                        self.phase = .running(p.stage)
                    }
                }, isCancelled: { flag.isCancelled })
                await MainActor.run { [weak self] in
                    guard let self, self.generation == run else { return }
                    self.rows = result.proposals.map {
                        // Title credits are never placed unasked: text over
                        // picture is too easily a sign or a logo.
                        Row(proposal: $0, frame: $0.compositionFrame,
                            wantsPlacement: $0.confidence >= preselect && $0.label != .fftc && $0.label != .lftc)
                    }
                    self.notes = result.notes
                    self.usedSound = result.usedSound
                    self.progress = 1
                    self.phase = .finished
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.generation == run else { return }
                    self.phase = error is CancellationError ? .idle : .failed(error.localizedDescription)
                }
            }
        }
    }

    func cancel() {
        flag?.cancel()
        flag = nil
        task?.cancel()
        task = nil
        generation += 1
        if isRunning { phase = .idle }
    }

    /// Empty the list. The markers already placed stay in the film.
    func clear() {
        cancel()
        rows = []
        notes = []
        usedSound = false
        progress = 0
        phase = .idle
        identity = nil
    }

    /// Throw the proposals away if they describe another composition — or
    /// this one cut differently.
    func invalidate(unless current: String?) {
        guard let identity, identity != current else { return }
        clear()
    }

    // MARK: Placing

    func row(_ id: UUID) -> Row? { rows.first { $0.id == id } }

    /// Where a row's marker goes: label, reel, reel-local offset.
    func placement(for row: Row) -> CreditsPlacement? {
        CreditsTimebase.locate(row.frame, reelDurations: reelDurations).map { (row.label, $0.reel, $0.offset) }
    }

    func compositionFrame(reel: Int, offset: Int) -> Int {
        CreditsTimebase.compositionFrame(reel: reel, offset: offset, reelDurations: reelDurations)
    }

    /// The rows to place now that the run is over, asked for once. A label
    /// the film already carries — placed by hand, or by an earlier run — is
    /// left alone: the operator ticks it to move it.
    func takePending(skipping present: Set<DCPMarkerLabel>) -> [Row] {
        let pending = rows.filter { $0.wantsPlacement && $0.placedMarkerID == nil && !present.contains($0.label) }
        for i in rows.indices { rows[i].wantsPlacement = false }
        return pending
    }

    /// Record the marker a row put in the project. `displaced` is only
    /// recorded the first time: a nudge re-places the row's own marker, and
    /// must not forget what the first placement took out.
    func recordPlaced(_ id: UUID, marker: UUID?, displaced: CreditsDisplaced? = nil) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[i].placedMarkerID = marker
        if let displaced { rows[i].displaced = displaced }
    }

    func recordUnplaced(_ id: UUID) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[i].placedMarkerID = nil
        rows[i].displaced = []
    }

    /// Move a proposal by whole frames, inside the composition. Returns the
    /// new frame so the caller can show it and move its marker.
    @discardableResult
    func nudge(_ id: UUID, by delta: Int) -> Int? {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return nil }
        let total = reelDurations.reduce(0, +)
        rows[i].frame = min(max(0, rows[i].frame + delta), max(0, total - 1))
        return rows[i].frame
    }
}

/// Lets a progress value through only when its whole percent changes.
private final class PercentGate: @unchecked Sendable {
    private let lock = NSLock()
    private var last = -1

    func pass(_ fraction: Double) -> Bool {
        let percent = Int(fraction * 100)
        return lock.withLock {
            guard percent != last else { return false }
            last = percent
            return true
        }
    }
}
