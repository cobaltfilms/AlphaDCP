import Foundation
import AlphaDCPKit

// MARK: - Edits typed but not yet in the project
//
// A text field that commits when editing ends (the CPL's title) holds a draft
// the project does not have yet. On macOS a toolbar button, a menu command or
// ⌘S does not take focus away from a text field, so "editing ended" is not
// something to wait for: everything that reads the project for the operator —
// save, export, the package name, duplicate, play, closing the project,
// quitting — first asks `AlphaDCPModel.commitPendingEdits()`, and each draft
// registered here is written before the read.

/// The drafts waiting to be written, each with the closure that writes it.
@MainActor
final class PendingEdits {
    private var committers: [UUID: () -> Void] = [:]

    /// Note (or replace) a draft. `commit` writes it to the project.
    func note(_ token: UUID, commit: @escaping () -> Void) {
        committers[token] = commit
    }

    /// The draft was written, or abandoned.
    func drop(_ token: UUID) {
        committers.removeValue(forKey: token)
    }

    var isEmpty: Bool { committers.isEmpty }

    /// Write every draft. Each committer drops itself; the list is emptied
    /// first anyway so a committer that does not cannot run twice.
    func commitAll() {
        let pending = committers
        committers.removeAll()
        for commit in pending.values { commit() }
    }
}

/// The draft of one CPL's title, edited in `CommittedTitleField`.
///
/// A class, so the closure registered with `PendingEdits` reads the text as it
/// is when the commit happens rather than as it was when it was registered.
@MainActor
final class TitleDraft: ObservableObject {
    /// What the field shows.
    @Published var text = ""
    /// The CPL the draft belongs to.
    private(set) var compositionID: UUID?
    /// The project's title for that CPL as last seen: what the draft is
    /// compared with to know whether there is anything to write.
    private(set) var baseTitle = ""
    /// The last text this draft wrote. Its echo through the project is not
    /// an external change.
    private var lastCommitted: String?
    /// A CPL's "CPL 2" is shown as an empty field, under an ISDCF name
    /// proposed in its place (#10), and an empty field left alone keeps it.
    private var blankForUnnamed = false

    private let token = UUID()
    private var debounce: Task<Void, Never>?
    private weak var registry: PendingEdits?
    private var commitTitle: ((UUID, String) -> Void)?

    /// How long after the last keystroke the project catches up.
    var idleDelay: Duration = .milliseconds(400)

    var hasPendingEdit: Bool { compositionID != nil && pendingTitle != baseTitle }

    /// What a commit would write: the text, or — for a field showing an
    /// unnamed CPL as empty and still empty — the title it already has.
    private var pendingTitle: String {
        if blankForUnnamed, text.isEmpty, DCPPackageName.isUnnamedCPLTitle(baseTitle) {
            return baseTitle
        }
        return text
    }

    /// The text a title is shown as.
    private func shown(_ title: String) -> String {
        blankForUnnamed && DCPPackageName.isUnnamedCPLTitle(title) ? "" : title
    }

    /// Start a draft for a CPL — on appearing, and on switching CPL (after
    /// the previous draft was flushed).
    ///
    /// `blankForUnnamed`: show a CPL's "CPL n" as an empty field (the title
    /// field of a CPL, not the package's name).
    func start(title: String, compositionID: UUID, registry: PendingEdits?,
               blankForUnnamed: Bool = false,
               commit: @escaping (UUID, String) -> Void) {
        cancelPending()
        self.registry = registry
        self.commitTitle = commit
        self.compositionID = compositionID
        self.blankForUnnamed = blankForUnnamed
        baseTitle = title
        lastCommitted = nil
        text = shown(title)
    }

    /// The operator typed. Registered as pending at once, written after
    /// `idleDelay` without a further keystroke.
    func edited() {
        guard hasPendingEdit else {
            cancelPending()
            return
        }
        // Held strongly: a draft whose field went away without ending
        // editing (its window closed) is still written. The registry lets
        // go of it once written or dropped.
        registry?.note(token) { self.flush() }
        debounce?.cancel()
        let delay = idleDelay
        debounce = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    /// Write the draft now, if it differs from the project. One undo step.
    func flush() {
        cancelPending()
        let title = pendingTitle
        guard let id = compositionID, title != baseTitle else { return }
        lastCommitted = title
        baseTitle = title
        commitTitle?(id, title)
    }

    /// The project's title for `compositionID` changed.
    ///
    /// Anything but the echo of this draft's own commit is external — the
    /// naming helper, an undo — and wins over the draft, focused or not:
    /// keeping the old text would write it back over the change on the next
    /// commit.
    func projectTitleChanged(to title: String, for compositionID: UUID) {
        guard compositionID == self.compositionID else { return }
        if let committed = lastCommitted, committed == title {
            // Our own write coming back. The operator may have typed on.
            lastCommitted = nil
            baseTitle = title
            if !hasPendingEdit { cancelPending() }
            return
        }
        cancelPending()
        lastCommitted = nil
        baseTitle = title
        text = shown(title)
    }

    private func cancelPending() {
        debounce?.cancel()
        debounce = nil
        registry?.drop(token)
    }
}

/// The name of a Bin asset being typed in place — Rename… in the row's menu,
/// or a double-click on the row (#16). Both go through here, so both commit
/// the same way: on Return, on leaving the field, and before anything reads
/// the project (save, export, quit…), through `PendingEdits`. Escape drops it.
@MainActor
final class AssetRenameDraft: ObservableObject {
    /// What the field shows.
    @Published var text = ""
    /// The asset being renamed; nil when no field is open.
    @Published private(set) var assetID: UUID?

    private let token = UUID()
    private weak var registry: PendingEdits?
    private var commitName: ((UUID, String) -> Void)?

    var isEditing: Bool { assetID != nil }

    /// Open the field on an asset. A rename already open on another asset is
    /// written first, as leaving its field would have.
    func begin(assetID: UUID, name: String, registry: PendingEdits?,
               commit: @escaping (UUID, String) -> Void) {
        // Already open on this asset (a double-click on the row's icon while
        // typing): what was typed stays.
        if self.assetID == assetID { return }
        if self.assetID != nil { self.commit() }
        self.registry = registry
        self.commitName = commit
        self.assetID = assetID
        text = name
        // Pending from the moment the field opens: a ⌘S typed into it does
        // not end editing, and must not save the old name. Held strongly, as
        // `TitleDraft` is: the Bin that owns this draft goes away when the
        // navigator switches to another tab, and a save after that must
        // still write what was typed.
        registry?.note(token) { self.commit() }
    }

    /// Write the typed name. The caller decides whether it differs and how
    /// an empty one is read (`applyRename`).
    func commit() {
        guard let id = assetID else { return }
        let name = text
        close()
        commitName?(id, name)
    }

    /// Drop what was typed.
    func cancel() {
        close()
    }

    private func close() {
        assetID = nil
        registry?.drop(token)
    }
}
