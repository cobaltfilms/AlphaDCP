import SwiftUI
import AlphaSubDCPNaming
import AlphaDCPKit
import AlphaSubCore

// MARK: - Marker editor (ST 429-7 MainMarkers, RDD 52 §8.5)
//
// Sits next to the CPL metadata editor and the subtitle inspector. Unlike
// `CPLMetadataEditor` this view is deliberately store-free: the multi-agent
// build has the store and the orchestrator changing in other files, so every
// input arrives as a parameter and every mutation leaves as a closure (see
// the file footer for the exact wiring contract).
//
// Two timebases are shown side by side everywhere an offset appears:
//   - reel-local offset (edit units) — what the CPL actually stores;
//   - composition timecode — what a lab reports when a fault comes back.
// Making the operator convert between the two in their head is where wrong
// offsets come from, so the editor never shows one without the other.
//
// All timecode strings go through AlphaSubCore's `Timecode` at the
// composition edit rate (snapped via `FrameRate.closest(to:)`, same display
// convention as the rest of the app). Nothing is formatted by hand.

struct MarkerEditor: View {

    // MARK: Inputs (all host-wired; see file footer)

    /// Every marker in the composition, with the reel it sits on.
    let markers: [(reelIndex: Int, marker: DCPMarker)]
    /// Per-reel duration in edit units, in reel order.
    let reelDurations: [Int]
    /// Composition edit rate (frames per second).
    let editRate: Double
    /// Whether the project profile can carry a marker track at all.
    let allowsMarkers: Bool
    /// Bv2.1 findings for this composition, from `Bv21MarkerRules.validate`.
    let findings: [Bv21MarkerRules.Finding]

    let onAdd: (DCPMarkerLabel, Int, Int, String?) -> Void

    let onDelete: (UUID) -> Void
    let onMove: (UUID, Int) -> Void
    let onAutoPlace: (Bool) -> Void
    let onSelect: (UUID) -> Void
    /// Cross-CPL actions, shown only when the project has more than one
    /// composition. All CPLs of a package share the same picture essence, so
    /// a marker placement that is right for one is right for all — offering
    /// these per CPL would be pure repetition. Same closure semantics as
    /// their single-CPL counterparts (`true` = replace existing).
    var compositionCount: Int = 1
    var onAutoPlaceAll: ((Bool) -> Void)? = nil
    var onDuplicateToAll: ((Bool) -> Void)? = nil
    /// Where the playhead is, as (reel, reel-local frame offset).
    ///
    /// A marker is placed at a moment you are looking at, so the form opens
    /// there rather than at reel 0 frame 1 — typing a frame number you already
    /// navigated to is work the app can do for you.
    var playhead: (reel: Int, offset: Int)? = nil

    /// Credits detection (optional; hidden when `credits` or
    /// `onDetectCredits` is nil). See the file footer.
    var credits: CreditsDetectionStore? = nil
    /// ContentKind is "feature", so FFEC and FFMC are required.
    var isFeature: Bool = true
    var onDetectCredits: ((CreditsDetectionOptions, Double, Double) -> Void)? = nil
    var onSetDetectedMarkers: (([CreditsPlacement]) -> [(placed: UUID?, displaced: CreditsDisplaced)])? = nil
    var onUnsetDetectedMarkers: (([(id: UUID, displaced: CreditsDisplaced)]) -> Void)? = nil
    var onSeekToFrame: ((Int) -> Void)? = nil

    // MARK: Add-form draft state

    @State private var draftLabel: DCPMarkerLabel = .ffoc
    @State private var draftReel: Int = 0
    @State private var draftOffsetText: String = "1"
    @State private var draftAnnotation: String = ""
    @State private var showAutoPlaceConfirmation = false
    @State private var showAutoPlaceAllConfirmation = false
    @State private var showDuplicateConfirmation = false
    @State private var showDetectSheet = false

    // MARK: - Body

    var body: some View {
        if allowsMarkers {
            editorForm
        } else {
            markersUnsupportedView
        }
    }

    private var editorForm: some View {
        Form {
            findingsSection
            autoPlaceSection
            if let credits, onDetectCredits != nil {
                DetectedCreditsSection(store: credits,
                                       editRate: editRate,
                                       markers: markers,
                                       onDetect: { showDetectSheet = true },
                                       onSet: { onSetDetectedMarkers?($0) ?? [] },
                                       onUnset: { onUnsetDetectedMarkers?($0) },
                                       onSeek: { onSeekToFrame?($0) })
            }
            markerListSection
            addSection
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showDetectSheet) {
            CreditsDetectionSheet(isFeature: isFeature) { options, tail, head in
                onDetectCredits?(options, tail, head)
            }
        }
    }

    /// A feature missing FFEC or FFMC — the error detection exists to clear.
    private var missingFeatureMarkers: Bool {
        isFeature && DCPMarkerLabel.requiredForFeature.contains { label in
            !markers.contains { $0.marker.label == label }
        }
    }

    // MARK: Profile gate

    /// The profile decides whether a marker track can be written at all
    /// (InterOp has no MainMarkers asset). Showing an editor here would offer
    /// edits that cannot be saved, so we explain instead.
    private var markersUnsupportedView: some View {
        ContentUnavailableView {
            Label("Markers Not Available", systemImage: "bookmark.slash")
        } description: {
            Text("Markers are a SMPTE ST 429-7 MainMarkers asset, which the current project profile cannot carry — an InterOp package has no marker track at all. Switch the project to a SMPTE profile to edit markers.")
        }
    }

    // MARK: Bv2.1 findings

    /// Findings live where they are fixed: "ContentKind is feature, so FFEC
    /// must be present" belongs next to the Add form, not in a separate panel.
    @ViewBuilder
    private var findingsSection: some View {
        if !findings.isEmpty {
            Section("Bv2.1 Conformance") {
                ForEach(Array(findings.enumerated()), id: \.offset) { _, finding in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: finding.severity == .error
                              ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(finding.severity == .error ? .red : .yellow)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: finding.message)
                            Text(verbatim: finding.clause)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                // The fix, next to the fault: finding the credits is what
                // clears a missing FFEC or FFMC.
                if missingFeatureMarkers, credits != nil, onDetectCredits != nil {
                    Button("Detect Credits…") { showDetectSheet = true }
                }
            }
        }
    }

    // MARK: Auto-place (RDD 52 §8.5)

    /// Recommended targets, straight from `Bv21MarkerRules.validate`: FFOC = 1
    /// (on the first reel), LFOC = last reel's Duration − 1.
    private var ffocTargetOffset: Int { 1 }
    private var lfocTargetReel: Int { max(0, reelDurations.count - 1) }
    private var lfocTargetOffset: Int { (reelDurations.last ?? 0) - 1 }

    private var existingFFOC: (reelIndex: Int, marker: DCPMarker)? {
        markers.first { $0.marker.label == .ffoc }
    }
    private var existingLFOC: (reelIndex: Int, marker: DCPMarker)? {
        markers.first { $0.marker.label == .lfoc }
    }

    private var autoPlaceSection: some View {
        Section {
            // Say exactly what the action will do before it does anything.
            VStack(alignment: .leading, spacing: 4) {
                Text("Places the markers RDD 52 §8.5 recommends for every composition:")
                if reelDurations.isEmpty {
                    Text("No reels yet — nothing to place against.")
                        .foregroundStyle(.secondary)
                } else {
                    Label {
                        Text("FFOC at offset 1 on reel 1 (\(compositionTimecode(reel: 0, offset: ffocTargetOffset)))")
                    } icon: { Image(systemName: "arrow.right.circle") }
                    Label {
                        Text("LFOC at offset \(lfocTargetOffset) on reel \(lfocTargetReel + 1) (\(compositionTimecode(reel: lfocTargetReel, offset: lfocTargetOffset))) — last reel's duration − 1")
                    } icon: { Image(systemName: "arrow.right.circle") }
                }
                // Never silently overwrite: name what already exists.
                if let ffoc = existingFFOC {
                    Text("FFOC already exists on reel \(ffoc.reelIndex + 1) at offset \(ffoc.marker.offsetEditUnits).")
                        .foregroundStyle(.secondary)
                }
                if let lfoc = existingLFOC {
                    Text("LFOC already exists on reel \(lfoc.reelIndex + 1) at offset \(lfoc.marker.offsetEditUnits).")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.callout)

            Button("Auto-Place FFOC & LFOC") {
                if existingFFOC == nil && existingLFOC == nil {
                    onAutoPlace(false)
                } else {
                    showAutoPlaceConfirmation = true
                }
            }
            .disabled(reelDurations.isEmpty || lfocTargetOffset < 0)
            .confirmationDialog(
                "FFOC or LFOC already exists",
                isPresented: $showAutoPlaceConfirmation,
                titleVisibility: .visible
            ) {
                Button("Replace with Recommended Values") { onAutoPlace(true) }
                Button("Keep Existing, Add Missing Only") { onAutoPlace(false) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Replace moves the existing marker(s) to the RDD 52 §8.5 offsets; keeping them only adds whichever of FFOC/LFOC is missing.")
            }

            // Same placement, every CPL at once: the picture essence is
            // shared, so the §8.5 targets are identical on each. Touching CPLs
            // the user is not looking at always warrants a confirmation.
            if compositionCount > 1, let onAutoPlaceAll {
                Button("Auto-Place on All CPLs") { showAutoPlaceAllConfirmation = true }
                    .disabled(reelDurations.isEmpty || lfocTargetOffset < 0)
                    .confirmationDialog(
                        "Auto-Place on All CPLs",
                        isPresented: $showAutoPlaceAllConfirmation,
                        titleVisibility: .visible
                    ) {
                        Button("Replace Existing Everywhere") { onAutoPlaceAll(true) }
                        Button("Add Missing Only") { onAutoPlaceAll(false) }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Places FFOC = 1 and LFOC = the last frame on every one of the \(compositionCount) CPLs. They share the same picture essence, so the RDD 52 §8.5 positions are identical everywhere.")
                    }
            }
        } header: {
            Text("Auto-Place")
        } footer: {
            Text("RDD 52 §8.5 recommendation: FFOC = 1, LFOC = last reel's Duration − 1.")
        }
    }

    // MARK: Marker list

    /// Playback order: composition frame, then label, so the list reads top to
    /// bottom the way the film plays.
    private var orderedMarkers: [(reelIndex: Int, marker: DCPMarker)] {
        markers.sorted {
            let a = compositionFrame(reel: $0.reelIndex, offset: $0.marker.offsetEditUnits)
            let b = compositionFrame(reel: $1.reelIndex, offset: $1.marker.offsetEditUnits)
            return a == b ? $0.marker.label.rawValue < $1.marker.label.rawValue : a < b
        }
    }

    @ViewBuilder
    private var markerListSection: some View {
        Section("Markers (\(markers.count))") {
            if markers.isEmpty {
                Text("No markers yet.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(orderedMarkers, id: \.marker.id) { entry in
                    markerRow(reelIndex: entry.reelIndex, marker: entry.marker)
                }
                // This CPL's set is usually the reference one (it was just
                // edited); copying it spares re-placing every marker on the
                // CPLs that share the same essence.
                if compositionCount > 1, let onDuplicateToAll {
                    Button("Duplicate These Markers to All CPLs…") { showDuplicateConfirmation = true }
                        .confirmationDialog(
                            "Duplicate These Markers to All CPLs…",
                            isPresented: $showDuplicateConfirmation,
                            titleVisibility: .visible
                        ) {
                            Button("Replace Existing Markers") { onDuplicateToAll(true) }
                            Button("Add Missing Labels Only") { onDuplicateToAll(false) }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("Every other CPL will carry this marker set. Replace removes the markers a CPL already has; Add Missing only copies the labels it lacks.")
                        }
                }
            }
        }
    }

    private func markerRow(reelIndex: Int, marker: DCPMarker) -> some View {
        let duration = reelDuration(reelIndex)
        return HStack(alignment: .center, spacing: 12) {
            // Tapping seeks the playhead — the host owns the player.
            Button { onSelect(marker.id) } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(verbatim: marker.label.rawValue)
                            .font(.headline)
                            .foregroundStyle(DCPPalette.marker)
                        Text(verbatim: marker.label.displayName)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 4) {
                        Text("Reel \(reelIndex + 1) · offset \(marker.offsetEditUnits) (\(reelTimecode(reel: reelIndex, offset: marker.offsetEditUnits)))")
                        Text("·")
                        Text(verbatim: compositionTimecode(reel: reelIndex, offset: marker.offsetEditUnits))
                            .fontWeight(.medium)
                        Text("composition")
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    if let annotation = marker.annotation, !annotation.isEmpty {
                        Text(verbatim: annotation)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
            .buttonStyle(.plain)

            Spacer(minLength: 8)

            // Offset edits commit immediately through onMove; the range keeps
            // the marker inside its reel so the editor cannot author the
            // "offset outside reel" structural finding itself.
            Stepper(value: Binding(
                get: { marker.offsetEditUnits },
                set: { onMove(marker.id, $0) }
            ), in: 0...max(0, duration - 1)) {
                EmptyView()
            }
            .labelsHidden()

            Button(role: .destructive) { onDelete(marker.id) } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help(String(localized: "Delete this marker"))
        }
    }

    // MARK: Add form

    /// Move the draft to wherever the playhead is now.
    private func seedDraftFromPlayhead() {
        guard let playhead else { return }
        draftReel = playhead.reel
        draftOffsetText = String(playhead.offset)
        draftOffsetEdited = false
    }

    /// True once the user has typed an offset, so a moving playhead stops
    /// overwriting what they are entering.
    @State private var draftOffsetEdited = false

    private var draftOffset: Int? { Int(draftOffsetText.trimmingCharacters(in: .whitespaces)) }

    private var draftReelClamped: Int {
        min(max(0, draftReel), max(0, reelDurations.count - 1))
    }

    /// Valid only when the offset parses and lands inside the chosen reel.
    private var draftIsValid: Bool {
        guard let offset = draftOffset, !reelDurations.isEmpty else { return false }
        return offset >= 0 && offset < reelDuration(draftReelClamped)
    }

    private var addSection: some View {
        Section {
            Picker("Label", selection: $draftLabel) {
                ForEach(DCPMarkerLabel.allCases, id: \.self) { label in
                    Text("\(label.rawValue) — \(label.displayName)").tag(label)
                }
            }

            Picker("Reel", selection: $draftReel) {
                ForEach(reelDurations.indices, id: \.self) { index in
                    Text("Reel \(index + 1)").tag(index)
                }
            }

            LabeledContent("Offset (frames)") {
                HStack(spacing: 8) {
                    TextField("0", text: $draftOffsetText)
                        .onChange(of: draftOffsetText) { _, _ in draftOffsetEdited = true }
                        .frame(width: 80)
                        .multilineTextAlignment(.trailing)
                    // Live timecode beside the frame count, both timebases.
                    if let offset = draftOffset {
                        Text("\(reelTimecode(reel: draftReelClamped, offset: offset)) reel · \(compositionTimecode(reel: draftReelClamped, offset: offset)) comp")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            TextField("Annotation (optional)", text: $draftAnnotation)

            HStack {
                if !draftIsValid, let offset = draftOffset, !reelDurations.isEmpty {
                    Text("Offset must be 0…\(max(0, reelDuration(draftReelClamped) - 1)) on reel \(draftReelClamped + 1) (got \(offset)).")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                Spacer()
                Button("Add Marker") {
                    guard let offset = draftOffset else { return }
                    let annotation = draftAnnotation.trimmingCharacters(in: .whitespaces)
                    onAdd(draftLabel, draftReelClamped, offset, annotation.isEmpty ? nil : annotation)
                    draftAnnotation = ""
                }
                .disabled(!draftIsValid)
            }
        } header: {
            HStack {
                Text("Add Marker")
                Spacer()
                if playhead != nil {
                    Button("At Playhead", action: seedDraftFromPlayhead)
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .help("Set the reel and offset to the current playhead position")
                }
            }
        }
        // Open the form where the user is looking. It re-seeds as the playhead
        // moves, so the values are current when they reach for Add — but only
        // while they have not started typing an offset themselves.
        .onAppear(perform: seedDraftFromPlayhead)
        .onChange(of: playhead?.reel) { _, _ in seedDraftFromPlayhead() }
        .onChange(of: playhead?.offset) { _, _ in
            if !draftOffsetEdited { seedDraftFromPlayhead() }
        }
    }

    // MARK: - Timebase helpers

    private var displayRate: FrameRate { .closest(to: editRate) }

    private func reelDuration(_ reelIndex: Int) -> Int {
        guard reelDurations.indices.contains(reelIndex) else { return 0 }
        return reelDurations[reelIndex]
    }

    /// Composition frame = every earlier reel's duration + the reel-local
    /// offset. This is the arithmetic a lab report assumes.
    private func compositionFrame(reel: Int, offset: Int) -> Int {
        let clamped = max(0, min(reel, reelDurations.count))
        return reelDurations.prefix(clamped).reduce(0, +) + offset
    }

    private func timecodeString(forCompositionFrame frame: Int) -> String {
        MarkerTimebase.timecode(frame: frame, editRate: editRate)
    }

    private func reelTimecode(reel: Int, offset: Int) -> String {
        timecodeString(forCompositionFrame: offset)
    }

    private func compositionTimecode(reel: Int, offset: Int) -> String {
        timecodeString(forCompositionFrame: compositionFrame(reel: reel, offset: offset))
    }
}

// MARK: - Host wiring contract
//
// The orchestrator (AlphaDCPContentView) must supply:
//
//   markers:        store's marker sets flattened to [(reelIndex, marker)]
//   reelDurations:  composition's per-reel durations in edit units
//   editRate:       composition edit rate (Double)
//   allowsMarkers:  project profile supports a MainMarkers track
//                   (false for InterOp — the editor shows an explanation)
//   findings:       Bv21MarkerRules.validate(input) for this composition
//
//   onAdd(label, reelIndex, offset, annotation)
//       Insert a new marker on reel `reelIndex` at reel-local `offset`.
//   onDelete(id)
//       Remove the marker with that UUID.
//   onMove(id, newOffset)
//       Change the marker's reel-local offset (its reel does not change).
//   onAutoPlace(replaceExisting)
//       Place FFOC = 1 on reel 0 and LFOC = (last reel duration − 1) on the
//       last reel, per RDD 52 §8.5. When `replaceExisting` is false the host
//       must only add whichever of the two is missing; when true it moves an
//       existing FFOC/LFOC to the recommended value instead of duplicating.
//   onSelect(id)
//       Seek the playhead to the marker's composition position.
//
// Cross-CPL (optional; hidden when compositionCount ≤ 1 or the closure is nil):
//
//   compositionCount
//       How many CPLs the project carries.
//   onAutoPlaceAll(replaceExisting)
//       Same placement as onAutoPlace, applied to every composition — valid
//       because all CPLs share the same picture essence.
//   onDuplicateToAll(replaceExisting)
//       Copy this composition's marker set onto every other composition.
//
// Credits detection (optional; hidden when `credits` or `onDetectCredits` is nil):
//
//   credits
//       The model's CreditsDetectionStore — observed by the section itself.
//   isFeature
//       ContentKind is "feature": FFEC/FFMC required, detection offered next
//       to the finding that says they are missing.
//   onDetectCredits(options, tailMinutes, headMinutes)
//       Start a run over the selected composition.
//   onSetDetectedMarkers(placements) -> [(placed, displaced)]
//       Put each label's marker at (reel, offset) via DCPProjectStore.setMarker,
//       ONE undo step for the whole array, and hand back what each placed and
//       displaced. Called when a proposal is ticked or nudged, and for the
//       confident ones when a run finishes.
//   onUnsetDetectedMarkers([(id, displaced)])
//       DCPProjectStore.unsetMarker for each — one undo step.
//   onSeekToFrame(compositionFrame)
//       Move the playhead to a proposal's frame.
//
// Every mutating closure is one undo unit — the host should do
// `markDirty()` + `snapshotForUndo()` per call, matching CPLMetadataEditor's
// discipline.
