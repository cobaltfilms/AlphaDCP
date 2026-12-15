import Foundation
import Combine
import AlphaDCPKit

// MARK: - The timeline and the Composition pane, pointing into the Assets
//
// Hovering an essence on the timeline or in the Composition pane lights its
// row in the Assets; clicking it selects that row (#30) — unless a panel that
// edits the selection is using it, and then the click only points at the row.
//
// The hover is NOT on AlphaDCPModel. Every view that observes the model
// redraws when it publishes, and the pointer crossing from one clip to the
// next would redraw the whole window. Each Bin row's ground observes this
// object on its own (`BinRowGround`), and redraws only when its own state
// changes.

@MainActor
final class AssetLink: ObservableObject {
    /// The Bin row under the pointer elsewhere, or nil.
    @Published private(set) var hoveredID: UUID?
    /// A row a click pointed at without selecting it: lit like a hover, and
    /// kept until the next click on a clip or the next selection.
    @Published private(set) var revealedID: UUID?
    /// Moves on every click on a clip, so the Bin scrolls to the row even
    /// when it was already chosen.
    @Published private(set) var revealSerial = 0
    private(set) var revealID: UUID?
    /// Set by a selection made here, taken by the main window's reaction to
    /// a change of selection: a click on a clip is not a click on a Bin row,
    /// and must not switch the inspector to Inspect or unfold it.
    private var selectionFromLink = false

    /// Whether the Reformat tab is on screen — in the inspector, or torn off
    /// into its own window. The main window keeps it current.
    var reformatShown = false
    /// Panels holding an edit of the selected row that a change of selection
    /// would throw away (the Inspect tab's Name field while it is typed in).
    private var holds: Set<String> = []

    /// The pointer is over the essence `id` (nil: over none).
    func hover(_ id: UUID?) {
        if hoveredID != id { hoveredID = id }
    }

    /// Whether row `id` is lit — hovered or pointed at — on each change of
    /// that answer only, so a row hears nothing when other rows change.
    func isLit(_ id: UUID) -> AnyPublisher<Bool, Never> {
        $hoveredID.combineLatest($revealedID)
            .map { $0 == id || $1 == id }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    /// The pointer left the essence `id` — clears only if it is still the
    /// one lit, so leaving one row after entering the next keeps the next.
    func endHover(_ id: UUID) {
        if hoveredID == id { hoveredID = nil }
    }

    /// `key` holds (or no longer holds) an edit of the selected row.
    func setHold(_ key: String, _ holding: Bool) {
        if holding { holds.insert(key) } else { holds.remove(key) }
    }

    /// What a click on the clip of `id` does.
    enum ClickOutcome: Equatable {
        /// The row becomes the selection.
        case select
        /// The row is pointed at; the selection stays, because a panel
        /// editing it would lose its subject.
        case reveal
    }

    func outcome(ofClicking id: UUID, in model: AlphaDCPModel) -> ClickOutcome {
        if model.selectedBinItemID == id { return .select }
        if !holds.isEmpty { return .reveal }
        // Reformat edits the subtitle the selection designates. A click that
        // would change what it is about only points; one that leaves it on
        // the same subtitle (the Subtitles tab's track, which it falls back
        // to) selects as anywhere else.
        if reformatShown, case .target = model.reformatTargetResolution(),
           model.reformatTargetResolution(selecting: id) != model.reformatTargetResolution() {
            return .reveal
        }
        return .select
    }

    /// A click on the clip of `id`: select its row on `model`, or only point
    /// at it (see `outcome`). Either way the Bin brings it into view.
    @discardableResult
    func select(_ id: UUID, in model: AlphaDCPModel) -> ClickOutcome {
        revealID = id
        revealSerial &+= 1
        let outcome = outcome(ofClicking: id, in: model)
        switch outcome {
        case .reveal:
            revealedID = id
        case .select:
            revealedID = nil
            guard model.selectedBinItemID != id else { break }
            selectionFromLink = true
            model.selectedBinItemID = id
        }
        return outcome
    }

    /// "Inspect" on the clip of `id`: the same outcome as a click on it
    /// (`select`), and whether the Inspect tab may then be opened on it —
    /// only when the row became the selection. While a panel holds the
    /// selection (a name typed in Inspect) or Reformat is choosing its
    /// target, the row is only pointed at and the inspector stays as it is,
    /// so nothing being typed is dropped.
    @discardableResult
    func inspect(_ id: UUID, in model: AlphaDCPModel) -> Bool {
        select(id, in: model) == .select
    }

    /// The selection changed: a row pointed at stops being lit.
    func selectionChanged() {
        if revealedID != nil { revealedID = nil }
    }

    /// Whether the selection change being handled came from `select`. Reads
    /// once: the next change is the operator's again.
    func takeSelectionFromLink() -> Bool {
        defer { selectionFromLink = false }
        return selectionFromLink
    }
}
