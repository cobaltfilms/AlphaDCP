import Foundation

// MARK: - Where the window's tabs land
//
// The tabs each pane shows are remembered by their raw value
// (`WindowLayoutStore`). A tab this build no longer has must still land on
// one it has, never on nothing — a layout saved by an earlier build is
// restored without loss of anything that still exists. Pure, so every stored
// value is tested without a window.

extension AlphaDCPContentView.NavigatorTab {
    /// What the navigator shows for a station that never chose.
    static let `default`: Self = .assets

    /// The navigator's Compositions tab, as earlier builds stored it.
    static let retiredCompositions = "Compositions"

    /// The tab a stored value restores as: itself when it still exists;
    /// Assets for the retired Compositions tab, for nothing stored and for
    /// anything unreadable.
    static func restored(stored: String?) -> Self {
        stored.flatMap(Self.init(rawValue:)) ?? .default
    }
}

extension AlphaDCPContentView.CentreTab {
    /// The Quality Control tab the pane under the viewer had, as earlier
    /// builds stored it. It is the navigator's now.
    static let retiredQualityControl = "Quality Control"

    /// The tab a stored value restores as: itself when it still exists;
    /// Composition for the retired Quality Control tab (the pane stays open
    /// on a tab of its own, not on the timeline the operator had left);
    /// Timeline for nothing stored and anything unreadable.
    static func restored(stored: String?) -> Self {
        if stored == retiredQualityControl { return .reels }
        return stored.flatMap(Self.init(rawValue:)) ?? .timeline
    }
}

// MARK: - Showing Quality Control

/// The navigator as the reveal rule sees it.
struct NavigatorPaneState: Equatable {
    var tab: AlphaDCPContentView.NavigatorTab
    var isCollapsed: Bool
}

/// When the navigator turns to Quality Control.
///
/// Only when the operator asks: clicking the QC readout in the status bar
/// (the one control that showed the Quality Control tab under the viewer),
/// or anything else that is a request to see it. A check that starts or
/// finishes on its own — the QC after an export, a run finishing while the
/// operator works in the Assets — never takes the navigator away from what
/// it shows.
enum QualityControlReveal {
    enum Trigger: Equatable {
        /// The operator asked to see Quality Control.
        case operatorAction
        /// A check started or finished without the operator asking here.
        case background
    }

    /// What answering `trigger` does.
    struct Outcome: Equatable {
        /// The navigator afterwards.
        var navigator: NavigatorPaneState
        /// Bring the torn-off Quality Control window forward.
        var bringsWindowForward = false
    }

    /// The navigator on Quality Control and unfolded for an operator's
    /// request; untouched otherwise. When Quality Control is torn off into
    /// its own window, the request brings that window forward and leaves the
    /// navigator alone: its tab would only say "in its own window" and hide
    /// the Assets.
    static func apply(_ trigger: Trigger, to state: NavigatorPaneState,
                      tornOff: Bool = false) -> Outcome {
        guard trigger == .operatorAction else { return Outcome(navigator: state) }
        guard !tornOff else { return Outcome(navigator: state, bringsWindowForward: true) }
        return Outcome(navigator: NavigatorPaneState(tab: .qualityControl, isCollapsed: false))
    }
}
