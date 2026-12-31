import SwiftUI
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPNaming
import AlphaSubUI
import AlphaSubVideo
import AlphaDCPKit

// MARK: - The AlphaDCP window
//
// Three panes and a validation strip, per the UX plan: the package outline on
// the left, the inspector on the right, and a persistent conformance readout
// along the bottom.
//
// The bottom strip is the deliberate departure from how easyDCP works. Its
// validation is a report you run *after* generating a package; here it is
// always on screen and recomputed as you type, so "is this Bv2.1?" is a
// property of the document rather than the outcome of a separate step.

struct AlphaDCPContentView: View {
    @ObservedObject var model: AlphaDCPModel
    /// NOT observed here. The engine publishes its clock thirty times a
    /// second while the picture plays, and observing it rebuilt this whole
    /// window each time: the main thread had nothing left and the timeline
    /// scrolled in jerks (2026-11-18). `AlphaDCPModel` does not republish the
    /// engine's changes either, so what reads the playhead as it renders —
    /// the marker form's default position, the Subtitles tab's
    /// follow-the-playhead — is built inside `PlayheadObserving`, which
    /// observes it. (Computed once at time zero, a new marker used to land on
    /// the reel's first frame wherever the playhead was.)
    private let engine: PlaybackEngine

    /// Owns the floating / fullscreen / second-display player windows.
    @StateObject private var playerWindows: DCPPlayerWindows

    init(model: AlphaDCPModel) {
        self.model = model
        self.engine = model.playbackEngine
        _playerWindows = StateObject(wrappedValue: DCPPlayerWindows(model: model))
        // The tabs the operator left each pane on (see `WindowLayoutStore`).
        let layout = WindowLayoutStore.shared
        // A tab this build no longer has (the navigator's Compositions)
        // lands on one it has: see `NavigatorTab.restored`.
        _navigatorTab = State(initialValue: NavigatorTab.restored(stored: layout.layout.tabs[.navigator]))
        _centreTab = State(initialValue: CentreTab.restored(stored: layout.layout.tabs[.centre]))
        _inspectorTab = State(initialValue: layout.tab(.inspector, default: InspectorPane.InspectorTab.metadata))
        _compositionListShown = State(initialValue: layout.compositionListShown)
    }

    /// Sizes, tabs and the findings drawer, per Mac (GitHub issue
    /// cobaltfilms/AlphaDCP#26). The folds above keep their own keys.
    private var layout: WindowLayoutStore { .shared }

    @State private var selection: OutlineSelection?

    /// Navigator tab. The Bin is reference material you glance at, so it lives
    /// at the side rather than taking workspace away from the timeline.
    @State private var navigatorTab: NavigatorTab = .default
    /// Which centre pane is showing. The timeline is the default because
    /// reel editing on a timeline is the thing this app has and easyDCP doesn't.
    @State private var centreTab: CentreTab = .timeline
    /// The Composition tab shows the project's CPLs as a list — the tab's
    /// label and the CPL's whole name on a line each — rather than one CPL
    /// behind its tabs. Remembered with the layout.
    @State private var compositionListShown = false

    // Timeline view state. Reel selection is separate from the outline's
    // because a merge selects a *range*, which the outline can't express.
    /// Profile the user picked that would discard markers, held until they
    /// confirm. Two pieces of state rather than one optional tuple so the
    /// alert's count text stays stable while it animates away.
    @State private var pendingProfile: DCPProfile?
    @State private var markersAtRisk = 0

    /// Which inspector tab is showing, and which panels have been torn off
    /// into their own windows.
    @State private var inspectorTab: InspectorPane.InspectorTab = .metadata
    /// A Finder drag is over the window, outside the Assets and the timeline.
    @State private var mainDropTargeted = false
    @StateObject private var panels = DetachedPanelController()
    /// Per-channel waveforms for the timeline's SOUND lane. Owned here rather
    /// than by the model: the analysis reports progress as it runs, and
    /// publishing that from the model would redraw the whole window per
    /// percentage point.
    @StateObject private var waveforms = TimelineWaveformStore()
    // The track the Subtitles tab shows is `model.inspectedSubtitleSourceID`:
    // the Reformat tab falls back to it, and has to be able to from a window
    // of its own.

    /// Which side panes are folded to their edge. Persisted, because a
    /// window layout you chose is a preference, not a per-document accident:
    /// reopening a project should look the way you left it.
    @AppStorage(PaneFoldKey.navigator) private var navigatorCollapsed = false
    @AppStorage(PaneFoldKey.inspector) private var inspectorCollapsed = false
    /// The centre pane folds downward, which hands the whole column to the
    /// picture — the "watch it" half of watch → scrub → cut → check.
    @AppStorage(PaneFoldKey.centre) private var centreCollapsed = false
    /// Read only to unfold the inspector when the meters are asked for
    /// there, and fold it back after (`InspectorMeterFold`).
    @AppStorage(PanelVisibilityKey.audioMeters) private var showAudioMeters = false
    @AppStorage(PanelVisibilityKey.audioMetersPlacement) private var meterPlacement: AudioMeterPlacement = .default
    @State private var meterFold = InspectorMeterFold()

    @State private var reelSelection: Set<Int> = []
    @State private var visibleStart: Double = 0
    @State private var visibleDuration: Double = 0   // 0 = fit all

    /// The navigator's tabs. Its Compositions tab is gone (operators,
    /// 2026-12): it repeated the Composition pane under the viewer, whose
    /// list now shows the CPLs' whole names, and being the default it hid
    /// the Assets. The raw values are the stored ones: never renamed.
    ///
    /// Quality Control is here, beside the Assets, rather than under the
    /// viewer (operators, 2026-12): it is a tool of its own, not tied to the
    /// picture on screen.
    enum NavigatorTab: String, CaseIterable {
        case assets = "Assets", qualityControl = "Quality Control"
    }
    /// "Composition", not "Reels". The pane edits a CPL — its title, its
    /// language, its reels and what each reel carries — and calling it after
    /// one of the things inside it sent people looking for composition
    /// settings somewhere else.
    /// Its Quality Control tab moved to the navigator; a stored one restores
    /// as Composition (`CentreTab.restored`).
    enum CentreTab: String, CaseIterable {
        case timeline = "Timeline", reels = "Composition"
    }
    /// The Quality Control tab's tear-off id. Still the id it had under the
    /// viewer: its torn-off window keeps the frame AppKit saved under it.
    static let qcPanelID = "centre.qc"
    /// The centre column's minimum width, which the side panes never take.
    static let centreMinimumWidth: CGFloat = 420
    /// What fitting a remembered timeline height leaves the player at least.
    /// The player's own minimum (it depends on the meters and scopes) is
    /// enforced by the split view on top of this.
    static let playerMinimumHeight: CGFloat = 200

    var body: some View {
        Group {
            if let store = model.store {
                loaded(store)
            } else {
                WelcomeView(model: model)
            }
        }
        // The console look (see Console/): AlphaDCP's cyan as the one accent.
        // Dark or light as Settings choose; the player and the timeline stay
        // dark in every case.
        .consoleAccent(.dcp)
        .navigationTitle(model.windowTitle)
        // The title bar's own text is drawn by this installer, not by
        // `.navigationTitle` (which still names the window in the Window menu):
        // the project's name and "— Edited" in the centre, and the dot in the
        // close button. With nothing open the centre stays blank — the
        // accessory already says AlphaDCP.
        .background(TitlebarBadgeInstaller(title: model.isLoaded ? model.windowTitle : "",
                                           isEdited: model.isLoaded && model.isDirty)
                        .frame(width: 0, height: 0))
        // No shared glass capsule behind the items (macOS 26+).
        .modifier(ToolbarWithoutSharedBackground { toolbar })
        .onChange(of: navigatorTab) { _, tab in
            layout.setTab(.navigator, tab, default: NavigatorTab.default)
        }
        .onChange(of: centreTab) { _, tab in
            layout.setTab(.centre, tab, default: CentreTab.timeline)
        }
        .onChange(of: compositionListShown) { _, shown in layout.setCompositionListShown(shown) }
        .onChange(of: showAudioMeters) { _, _ in foldForMeters() }
        .onChange(of: meterPlacement) { _, _ in foldForMeters() }
        .onChange(of: inspectorCollapsed) { _, folded in meterFold.inspectorFoldChanged(to: folded) }
        // View ▸ Reset Layout. Torn-off panels come back first, so no panel
        // window saves its frame after the frames were cleared.
        .onReceive(NotificationCenter.default.publisher(for: WindowLayoutStore.willReset)) { _ in
            for id in Array(panels.detached) { panels.reattach(id: id) }
            // The layout goes back to its defaults: an unfold made for the
            // meters is no longer one to undo.
            meterFold = InspectorMeterFold()
        }
        .onReceive(NotificationCenter.default.publisher(for: WindowLayoutStore.didReset)) { _ in
            navigatorTab = .default
            centreTab = .timeline
            inspectorTab = .metadata
            compositionListShown = false
        }
        // Same treatment as AlphaSub's: a banner at the bottom of the window,
        // self-clearing, tap to dismiss. It was a pill in the toolbar, where it
        // competed with the controls, truncated, and stayed until something
        // else replaced it.
        .overlay(alignment: .bottom) {
            if let message = model.message {
                HStack(alignment: .top, spacing: 8) {
                    // Information is not a warning: one sign per kind.
                    Image(systemName: model.messageKind.symbolName)
                        .foregroundStyle(model.messageKind == .warning
                                         ? AnyShapeStyle(Color.yellow) : AnyShapeStyle(.secondary))
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                )
                .shadow(radius: 3, y: 1)
                .padding(.bottom, 24)
                .padding(.horizontal, 24)
                .frame(maxWidth: 520, alignment: .center)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .onTapGesture { model.dismissMessage() }
                .accessibilityIdentifier("transientMessage")
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.message)
        // At body level, NOT inside loaded(store): New Project is reachable
        // from the welcome screen, where there is no store, so a sheet
        // attached to the loaded branch could never appear — which is exactly
        // why the button did nothing.
        // The app starts on an untitled project, not on the welcome page, so
        // this is where a DCP dragged in from the Finder actually lands. It
        // was ignored here: only the Assets pane took a drop.
        .overlay { LandingDropHighlight(targeted: mainDropTargeted) }
        .onDrop(of: [.fileURL], isTargeted: $mainDropTargeted) { providers in
            LandingDrop.load(providers) { model.handleMainWindowDrop($0) }
        }
        .sheet(isPresented: $model.showingNewProject) {
            NewProjectSheet(
                onCreate: { title, profile, fps in
                    model.createProject(title: title, profile: profile, fps: fps)
                },
                onCancel: {
                    model.pendingNewProjectAssets = []
                    model.showingNewProject = false
                })
        }
    }

    /// The meters were turned on or off, or moved: the inspector unfolds
    /// for them, and folds back as it was found when they go.
    private func foldForMeters() {
        if let folded = meterFold.metersChanged(shown: showAudioMeters, placement: meterPlacement,
                                                inspectorFolded: inspectorCollapsed) {
            inspectorCollapsed = folded
        }
    }

    /// Show the navigator's Quality Control tab, unfolding the navigator —
    /// when the operator asked (`QualityControlReveal`). A check that
    /// merely finishes leaves the navigator where it is.
    private func revealQualityControl(_ trigger: QualityControlReveal.Trigger) {
        let now = NavigatorPaneState(tab: navigatorTab, isCollapsed: navigatorCollapsed)
        let outcome = QualityControlReveal.apply(trigger, to: now,
                                                 tornOff: panels.isDetached(Self.qcPanelID))
        if outcome.bringsWindowForward { panels.bringForward(id: Self.qcPanelID) }
        let next = outcome.navigator
        if next.isCollapsed != navigatorCollapsed { navigatorCollapsed = next.isCollapsed }
        if next.tab != navigatorTab { navigatorTab = next.tab }
    }

    /// Open the Inspect tab and unfold the inspector: a folded one would
    /// swallow the answer silently, and the click would read as "nothing
    /// happened". Not when the tab is torn off into its own window: it is
    /// already on screen there. Given the row selected, it stays on Reformat
    /// when that is a subtitle: there the click chooses what to reformat
    /// next, and being sent to Inspect on every change of target made the tab
    /// unusable. Nothing ever switches TO Reformat.
    private func showInspect(unlessReformatting id: UUID? = nil) {
        guard !panels.isDetached(InspectorPane.InspectorTab.inspect.rawValue) else { return }
        let staysOnReformat = id.map {
            AlphaDCPModel.inspectorStaysOnReformat(
                showingReformat: inspectorTab == .reformat, selecting: $0, in: model.store,
                preferredCompositionID: model.selectedComposition?.uuid)
        } ?? false
        if !staysOnReformat {
            inspectorTab = .inspect
            layout.setTab(.inspector, InspectorPane.InspectorTab.inspect,
                          default: InspectorPane.InspectorTab.metadata)
        }
        inspectorCollapsed = false
    }

    /// "Inspect" on a timeline clip: what the file is, in one gesture,
    /// whichever tab the navigator shows. It stands for the click on a reel's
    /// slot in the navigator's outline of CPLs, which selected the Bin row and
    /// opened Inspect; a plain click on a clip only points at the row (#30).
    /// Selected as a click on the clip selects (`AssetLink.inspect`): a name
    /// being typed in Inspect holds the selection, and then the row is only
    /// pointed at.
    private func inspectEssence(_ id: UUID) {
        if model.assetLink.inspect(id, in: model) { showInspect() }
    }

    /// A new CPL with one reel (`AlphaDCPModel.addComposition`, as New
    /// Project makes one), and the selection that shows it.
    @discardableResult
    static func addComposition(_ model: AlphaDCPModel) -> OutlineSelection? {
        model.addComposition().map { .composition($0) }
    }

    private func toggleQualityControlWindow() {
        if panels.isDetached(Self.qcPanelID) {
            panels.reattach(id: Self.qcPanelID)
        } else {
            panels.detach(id: Self.qcPanelID, title: String(localized: "Quality Control"),
                          defaultSize: CGSize(width: 640, height: 460)) {
                QCWindowView(session: .shared, model: model)
            }
        }
    }

    // MARK: Loaded document

    @ViewBuilder
    private func loaded(_ store: DCPProjectStore) -> some View {
        VStack(spacing: 0) {
            HSplitView {
                CollapsiblePane(edge: .leading, title: "Navigator",
                                titleText: "Navigator",
                                isCollapsed: $navigatorCollapsed) {
                    navigator(store)
                        .frame(minWidth: LayoutExtent.navigatorWidth.minimum,
                               idealWidth: LayoutExtent.navigatorWidth.ideal)
                }

                // Centre: watch on top, assemble underneath. The player is
                // never hidden behind a tab — the core loop of a mastering
                // tool is watch → scrub → cut → check, and burying any step of
                // it is what makes easyDCP feel like a form to fill in.
                VSplitView {
                    PlayerArea(model: model,
                               composition: selectedComposition,
                               subtitleLayers: subtitleLayers(store),
                               packagePeaks: waveforms.peaks,
                               panels: panels,
                               playerWindows: playerWindows)
                        // The minimum is the player's own (it knows what
                        // it is showing); only the ideal is decided here.
                        .frame(idealHeight: 320)
                        // The picture is judged on dark, in every appearance.
                        .environment(\.colorScheme, .dark)

                    CollapsiblePane(edge: .bottom, title: "Timeline",
                                    titleText: "Timeline",
                                    isCollapsed: $centreCollapsed) {
                        centre(store)
                            .frame(minHeight: LayoutExtent.timelineHeight.minimum,
                                   idealHeight: LayoutExtent.timelineHeight.ideal)
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                            .clipped()
                    }
                    // The timeline's height, remembered per Mac.
                    .background(SplitLayoutAnchor(panes: [
                        .flexible(minimum: Self.playerMinimumHeight),
                        .remembered(.timelineHeight, collapsed: centreCollapsed),
                    ]).frame(width: 0, height: 0))
                }
                .frame(minWidth: Self.centreMinimumWidth)
                // The side panes' widths, remembered per Mac. On the centre
                // column because it is the one pane that never folds.
                .background(SplitLayoutAnchor(panes: [
                    .remembered(.navigatorWidth, collapsed: navigatorCollapsed),
                    .flexible(minimum: Self.centreMinimumWidth),
                    .remembered(.inspectorWidth, collapsed: inspectorCollapsed),
                ]).frame(width: 0, height: 0))

                CollapsiblePane(edge: .trailing, title: "Inspector",
                                titleText: "Inspector",
                                isCollapsed: $inspectorCollapsed) {
                    InspectorPane(
                        model: model, panels: panels, selection: selection,
                        tab: $inspectorTab,
                        rememberedTab: {
                            WindowLayoutStore.shared.tab(.inspector, default: InspectorPane.InspectorTab.metadata)
                        },
                        onChooseTab: { tab in
                            layout.setTab(.inspector, tab, default: InspectorPane.InspectorTab.metadata)
                        },
                        onCollapse: { inspectorCollapsed = true },
                        subtitleSources: store.project.subtitleSources,
                        cuesForSource: { store.track(for: $0)?.subtitles ?? [] },
                        compositionOffset: { id in
                            guard let composition = owningComposition(store, of: id)
                            else { return 0 }
                            return SubtitleTimebase.offset(forSourceID: id,
                                                           in: composition, store: store)
                        },
                        frameRate: FrameRate.closest(to: selectedComposition?.editRate ?? 24),
                        inspectorSourceID: $model.inspectedSubtitleSourceID,
                        sourceAtPlayhead: { sourceAtPlayhead(store) },
                        onSeek: { seconds in seekToCue(store, seconds: seconds) },
                        markerRows: markerRows(store),
                        reelDurations: selectedComposition?.reels.map(\.durationEditUnits) ?? [],
                        editRate: selectedComposition?.editRate ?? 24,
                        markerFindings: markerFindings(store),
                        playheadReelOffset: { playheadReelOffset },
                        onAddMarker: { label, reel, offset, annotation in
                            guard let id = selectedCompositionID else { return }
                            edit(store) { store in
                                _ = store.addMarker(label, at: offset, reel: reel,
                                                    of: id, annotation: annotation)
                                return nil
                            }
                        },
                        onDeleteMarker: { markerID in
                            edit(store) { store in
                                store.removeMarker(markerID); return nil
                            }
                        },
                        onMoveMarker: { markerID, offset in
                            edit(store) { store in
                                store.moveMarker(markerID, to: offset); return nil
                            }
                        },
                        onAutoPlaceMarkers: { replaceExisting in
                            guard let id = selectedCompositionID else { return }
                            edit(store) { store in
                                // "Replace" removes only the two labels auto-place
                                // owns. Clearing every marker would take out FFTC,
                                // FFOI and anything else the user placed by hand,
                                // which is not what replacing FFOC and LFOC means.
                                if replaceExisting {
                                    let owned: Set<DCPMarkerLabel> = [.ffoc, .lfoc]
                                    let doomed = store.project.markers
                                        .filter { $0.compositionID == id }
                                        .flatMap(\.markers)
                                        .filter { owned.contains($0.label) }
                                        .map(\.id)
                                    doomed.forEach(store.removeMarker)
                                }
                                _ = store.seedCompositionMarkers(of: id)
                                return nil
                            }
                        },
                        onSelectMarker: { markerID in
                            guard let seconds = markerTime(markerID, store) else { return }
                            model.seek(to: seconds)
                        },
                        compositionCount: store.project.compositions.count,
                        onAutoPlaceAllMarkers: { replaceExisting in
                            edit(store) { store in
                                _ = store.seedCompositionMarkersOnAll(replacing: replaceExisting)
                                return nil
                            }
                        },
                        onDuplicateMarkersToAll: { replaceExisting in
                            guard let id = selectedCompositionID else { return }
                            edit(store) { store in
                                _ = store.duplicateMarkers(from: id, replacing: replaceExisting)
                                return nil
                            }
                        },
                        onSetDetectedMarkers: { placements in
                            guard let id = selectedCompositionID else { return [] }
                            var results: [(placed: UUID?, displaced: CreditsDisplaced)] = []
                            edit(store) { store in
                                results = placements.map {
                                    store.setMarker($0.label, reel: $0.reel, offset: $0.offset, in: id)
                                }
                                return nil
                            }
                            return results
                        },
                        onUnsetDetectedMarkers: { items in
                            guard let id = selectedCompositionID else { return }
                            edit(store) { store in
                                for item in items {
                                    store.unsetMarker(item.id, restoring: item.displaced, in: id)
                                }
                                return nil
                            }
                        })
                        .frame(minWidth: LayoutExtent.inspectorWidth.minimum,
                               idealWidth: LayoutExtent.inspectorWidth.ideal)
                }
            }
            Hairline()
            FindingsHost(store: store, packageName: model.packageName?.name,
                         onNavigate: navigate, accessory: AnyView(
                // The QC matrix of this project's DCP, every family by name;
                // a click shows the navigator's Quality Control tab.
                DCPQCMatrixView(session: .shared, model: model, jobs: model.jobs, height: 22) {
                    revealQualityControl(.operatorAction)
                }),
                exportsVersionFile: model.naming.packageType == "VF")
        }
        .background(Theme.base)
        // Adopt the composition's frame rate as soon as one is selected, not
        // when playback starts: stepping and the timecode readouts have to be
        // right on a DCP you have opened but not yet played.
        .onAppear {
            model.selectedCompositionID = selectedCompositionID
            model.adoptTimebase(of: selectedComposition)
            // Resolved lazily, never captured: a detached player window
            // outlives the project it was opened from, and a captured store
            // would keep drawing the closed one's subtitles.
            playerWindows.subtitleLayerProvider = { [weak model] in
                guard let model, let store = model.store,
                      let composition = model.selectedComposition else { return [] }
                return SubtitleTimebase.layers(for: composition, store: store)
            }
            DCPPlayerWindowsHub.shared.register(playerWindows)
            playerWindows.compositionProvider = { [weak model] in
                model?.selectedComposition
            }
            playerWindows.pictureAreasProvider = { [weak model] in
                guard let model, let composition = model.selectedComposition else { return nil }
                return model.pictureAreas(for: composition)
            }
        }
        .onChange(of: selectedCompositionID) { _, id in
            model.selectedCompositionID = id
            model.adoptTimebase(of: selectedComposition)
            // The picture and sound follow the CPL in view (#46). A CPL opened
            // with its selection ("Play this CPL", an import) is already the
            // one playing by the time this runs, and is left alone.
            model.followSelectedComposition()
        }
        // Clicking a row in the Assets bin is the gesture that asks "what is
        // this?" — so it opens the answer, rather than leaving the user to
        // find a tab on the far side of the window. Not when the tab has been
        // torn off into its own window: it is already on screen there.
        // A clip click that only pointed at a Bin row (while Reformat is
        // using the selection) needs to know whether Reformat is on screen.
        .onChange(of: reformatShown, initial: true) { _, shown in
            model.assetLink.reformatShown = shown
        }
        .onChange(of: model.selectedBinItemID) { _, id in
            model.assetLink.selectionChanged()
            // A clip clicked on the timeline or in the Composition pane selects
            // its row too, but it was a click on the clip: whatever the
            // inspector is showing stays (#30).
            guard !model.assetLink.takeSelectionFromLink() else { return }
            guard let id, navigatorTab == .assets else { return }
            showInspect(unlessReformatting: id)
        }
        // Another project is open. A selection kept from the one before names
        // a CPL this one does not have: the timeline then asked to "Select a
        // composition" under a player already showing the first CPL. Back to
        // no selection, which is the first CPL.
        .onChange(of: model.store.map(ObjectIdentifier.init)) { _, _ in
            // The QC result on show was about the project before.
            DCPQCSession.shared.projectChanged(openProject: model.store?.project.id)
            guard let id = selectedCompositionID,
                  model.store?.project.compositions.contains(where: { $0.uuid == id }) != true
            else { return }
            selection = nil
            reelSelection = []
        }
        // Something created or duplicated a CPL and wants it shown. Selection
        // only — no playback — because a CPL that was just created has nothing
        // to play yet.
        .onChange(of: model.compositionToSelect) { _, requested in
            guard let requested, let store = model.store,
                  store.project.compositions.contains(where: { $0.uuid == requested })
            else { return }
            model.compositionToSelect = nil
            selection = .composition(requested)
        }
        // Something asked for a CPL — an import, or a cue belonging to another
        // version. The view owns the outline selection, so the request lands
        // here, becomes a selection, and opens the picture.
        .onChange(of: model.compositionToOpen) { _, requested in
            guard let requested, let store = model.store,
                  let composition = store.project.compositions
                      .first(where: { $0.uuid == requested.compositionID })
            else { return }
            model.compositionToOpen = nil
            selection = .composition(requested.compositionID)
            model.selectedCompositionID = requested.compositionID
            // Queued, not seeked: opening a CPL loads its audio, and that
            // resets the transport.
            if let seek = requested.seek { model.queueSeek(seek) }
            model.startDCPPlayback(composition: composition)
        }
        // The ported panels bind to the adapter, which the model owns for the
        // lifetime of the store. Building one here instead would hand them a
        // fresh `@ObservedObject` on every redraw and discard their in-flight
        // edits.
        .sheet(isPresented: $model.showingExport) {
            if let document = model.document {
                ExportWindow(document: document)
            }
        }
        .alert("Discard marker tracks?",
               isPresented: Binding(get: { pendingProfile != nil },
                                    set: { if !$0 { pendingProfile = nil } })) {
            Button("Cancel", role: .cancel) { pendingProfile = nil }
            Button("Discard", role: .destructive) {
                if let profile = pendingProfile { applyProfile(profile, store) }
                pendingProfile = nil
            }
        } message: {
            Text("\(markersAtRisk) marker track(s) will be removed. Only SMPTE Bv2.1 packages carry composition markers.")
        }
        .sheet(isPresented: $model.showingAudioImport) {
            AudioImportSheet(
                routing: $model.audioRouting,
                profile: store.project.profile,
                suggestedSource: model.pendingAudioSource,
                isEditing: model.editingSoundSourceID != nil,
                // One sound asset per import: wrapped, added to Assets, placed
                // only where the WAV was dropped (if it was). The source WAVs
                // are not added — they are inputs, not assets.
                onImport: { _, routing in model.importRoutedSound(routing) },
                onCancel: { model.cancelAudioImport() })
        }
        // Opened from the name it fills, and writes back to it (#8).
        .sheet(item: $model.namingRequest) { request in
            let project = store.project
            let named: DCPComposition? = {
                if case .composition(let id) = request.target { return project.composition(id) }
                return nil
            }()
            ISDCFNamingSheet(naming: model.naming,
                             standard: ExportNaming.standard(of: project) ?? project.standard,
                             fallbackTitle: (named ?? project.compositions.first)?.title ?? "Untitled",
                             allowsVersionFile: project.canBeVersionFile,
                             purpose: named.map { .composition(title: $0.title) } ?? .package,
                             original: request.titleOpened,
                             openedFields: request.fieldsOpened,
                             nameFacts: model.nameFacts(for: request),
                             storedMetadata: named.map { project.cplMetadata(for: $0.uuid) },
                             onUse: { model.useNamingResult($0, for: request) },
                             onCancel: { model.cancelNaming(request) })
        }
        .sheet(item: $model.subtitleFormattingRequest) { request in
            DCPSubtitleExportPanel(
                isSMPTE: store.project.profile.standard == .smpte,
                trackLanguageDisplay: request.sourceIDs.first
                    .flatMap { store.project.subtitleSource($0)?.language },
                initial: model.subtitleFormattingSettings(for: request.sourceIDs),
                confirmLabel: "Apply",
                headline: request.justImported
                    ? String(localized: "These subtitles came from a format that carries no font or styling. Choose how they look in the DCP — they are converted to DCP subtitle XML with these settings when the package is exported. You can change this later: right-click the subtitle in the Assets and choose Subtitle Formatting…")
                    : String(localized: "How these subtitles look in the DCP. The settings are written into the DCP subtitle XML when the package is exported.")
            ) { settings in
                model.applySubtitleFormatting(settings, to: request.sourceIDs)
            }
        }
        .sheet(isPresented: $model.showingVideoToDCP) {
            VideoToDCPSheet(compositionRate: model.videoImportRate,
                            packageProfile: store.project.profile,
                            bitRate: { store.project.packaging.pictureBitRate(for: $0) },
                            editing: model.editingPictureSource,
                            onImport: { model.importVideo($0) },
                            onCancel: { model.cancelVideoImport() },
                            initialSource: model.pendingVideoToDCPURL)
        }
        // No DeckLink settings sheet: every output setting is in the Video
        // Output menu, which stays usable while the picture is playing.
        //
        // The sound is analysed as soon as it is on a reel of the open
        // composition, whatever the centre pane shows. This used to hang off
        // the timeline itself, so nothing was computed until the Timeline tab
        // was opened — and a feature takes minutes (2026-11-23). The player's
        // meters draw from the same peaks.
        .task(id: selectedComposition.map(TimelineWaveformStore.identity(of:))) {
            waveforms.load(composition: selectedComposition, contentKeys: model.contentKeys,
                           project: store.project)
        }
    }

    // MARK: Navigator

    @ViewBuilder
    private func navigator(_ store: DCPProjectStore) -> some View {
        VStack(spacing: 0) {
            // Same chips as the inspector's tabs on the other side of the
            // window: one gesture, one appearance.
            PaneTabBar(tabs: NavigatorTab.allCases.map { candidate in
                PaneTab(title: candidate.rawValue,
                        isSelected: navigatorTab == candidate) {
                    navigatorTab = candidate
                }
            }, leading: AnyView(
                PaneCollapseButton(edge: .leading, isCollapsed: false,
                                   title: "Navigator", titleText: "Navigator") {
                    navigatorCollapsed = true
                })) {
                // Quality Control can float in its own window, as the
                // inspector's tabs can (owner, 2026-11-17).
                if navigatorTab == .qualityControl {
                    DetachButton(isDetached: panels.isDetached(Self.qcPanelID)) {
                        toggleQualityControlWindow()
                    }
                }
            }

            switch navigatorTab {
            case .qualityControl:
                // Any DCP, not only the selected composition's.
                if panels.isDetached(Self.qcPanelID) {
                    ContentUnavailableView {
                        Label("Quality Control is in its own window", systemImage: "macwindow.on.rectangle")
                    } actions: {
                        Button("Bring It Back") { panels.reattach(id: Self.qcPanelID) }
                    }
                } else {
                    QCWindowView(session: .shared, model: model, isWindow: false)
                }
            case .assets:
                BinView(store: store, model: model,
                        onPlaceAsset: place,
                        onImportVideo: model.importVideoAssets,
                        onImportAudio: model.importAudioAssets,
                        onImportSubtitles: model.importSubtitleFiles,
                        onRemoveSource: { id in
                            store.snapshotForUndo()
                            store.removeSource(id)
                            model.stopEditingInAlphaSub(sourceID: id)
                            model.markDirty()
                        })
            }
        }
        .background(Theme.panel)
    }

    // MARK: Centre

    @ViewBuilder
    private func centre(_ store: DCPProjectStore) -> some View {
        VStack(spacing: 0) {
            // The third tabbed pane, and now the same chips as the other two —
            // it would otherwise be the only segmented control left in the
            // window, which is the inconsistency this change is about.
            HStack {
                Spacer()
                PaneTabBar(tabs: CentreTab.allCases.map { candidate in
                    PaneTab(title: candidate.rawValue,
                            isSelected: centreTab == candidate) {
                        centreTab = candidate
                    }
                }) { EmptyView() }
                .fixedSize()
                Spacer()
            }
            // Pinned in an overlay rather than added to the HStack: the chips
            // are centred on the pane, and a sibling with real width would
            // shove them off centre by half its own size.
            .overlay(alignment: .trailing) {
                HStack(spacing: 6) {
                    // The CPLs as tabs, or as a list of their whole names.
                    if centreTab == .reels {
                        CompositionListToggle(isOn: $compositionListShown)
                    }
                    PaneCollapseButton(edge: .bottom, isCollapsed: false,
                                       title: "Timeline", titleText: "Timeline") {
                        centreCollapsed = true
                    }
                }
                .padding(.trailing, 8)
            }
            // The header grey across the whole pane, not only behind the
            // centred tabs.
            .background { ConsoleHeaderBackground() }

            // The package, then its CPLs: the folder's name above the tabs
            // and above the list alike, whatever the number of CPLs.
            if centreTab == .reels, PackageNameHeader.shows(store.project) {
                Hairline()
                PackageNameHeader(model: model, naming: model.naming, project: store.project)
                Hairline()
            }

            Group {
                if centreTab == .reels, compositionListShown, let document = model.document {
                    // The list with no CPL at all as well: its "+" is how
                    // the first one is made.
                    CPLListPane(document: document, model: model,
                                selectedCompositionID: selectedComposition?.uuid)
                        // One per document, for the reason below.
                        .id(ObjectIdentifier(document))
                } else if let composition = selectedComposition {
                    switch centreTab {
                    case .timeline:
                        timeline(store, composition)
                    case .reels:
                        // The one reel/CPL editor. There used to be a second,
                        // thinner one here while the full editor lived behind a
                        // modal — two places to look and two behaviours to keep
                        // in step. This is the superset, and it is no longer
                        // modal, so ⌘Z is the way back rather than a Cancel
                        // button.
                        if let document = model.document {
                            DCPReelEditorPane(document: document,
                                              selectedCompositionID: composition.uuid)
                                // One editor per document. Opening a project
                                // builds a new document, but the pane kept its
                                // identity — and with it the @StateObject editor
                                // made for the old one, which crashed on the next
                                // CPL-tab click (1.0.6 and 1.1.0b10 alike).
                                .id(ObjectIdentifier(document))
                        }
                    }
                } else {
                    // Only a project with no CPL at all gets here (with none
                    // selected the first is shown). A project saved after its
                    // last CPL was deleted opens like this, and the navigator's
                    // "+" that used to make one is gone: the way is here.
                    ContentUnavailableView {
                        Label("Select a composition", systemImage: "film.stack")
                    } description: {
                        Text("Choose a CPL to lay out its reels.")
                    } actions: {
                        Button("New Composition") {
                            if let made = Self.addComposition(model) { selection = made }
                        }
                    }
                }
            }
            // The content takes what is left and no more. Taller than the pane
            // — a marker lane added by a profile change, a long reel list — it
            // used to overflow the stack upwards as well as down, which pushed
            // the Timeline | Composition bar out of sight above it.
            .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
            .clipped()
        }
        .background(Theme.panel)
    }

    /// The Reformat tab is showing, in the inspector or in its own window.
    private var reformatShown: Bool {
        inspectorTab == .reformat
            || panels.isDetached(InspectorPane.InspectorTab.reformat.rawValue)
    }

    /// The timeline, wired to the store. Every handler is the same shape:
    /// snapshot for undo, mutate, then re-hand the boundaries to the transport
    /// — because a cut changes where reel 3 starts, and a stale badge is worse
    /// than no badge.
    @ViewBuilder
    private func timeline(_ store: DCPProjectStore, _ composition: DCPComposition) -> some View {
        let engine = model.playbackEngine
        let id = composition.uuid
        let rate = max(composition.editRate, 1)
        // One pass over the subtitle layers for both lists (they were two).
        let cues = SubtitleTimebase.timelineCues(for: composition, store: store)
        // Picture files the pool knows are encrypted, even where the reel's
        // ref carries no key id: the timeline must not try to decode them.
        let encryptedPictures = Set(store.project.assetPool.assets
            .filter { $0.kind == .picture && $0.isEncrypted }.map(\.path))

        // Keyed on what the analysis actually depends on — swapping a sound
        // asset re-analyses, and so does re-timing the reel it sits in,
        // because the audio is windowed to the reel and not to the file. The
        // store dedupes, so a redraw does not re-analyse a feature.
        ReelTimelineView(
            composition: composition,
            markerSets: markerSets(store, of: id),
            // Same values the overlay draws from, so a bar and the subtitle it
            // represents can never disagree about when it appears.
            cuesForTimeline: cues.spans,
            cueTextsForTimeline: cues.texts,
            waveformPeaks: waveforms.peaks,
            encryptedPicturePaths: encryptedPictures,
            // The lane shows the analysis running, or why it failed, instead
            // of sitting empty for the minutes a feature takes.
            soundAnalysis: TimelineSoundAnalysis(isAnalysing: waveforms.isAnalysing,
                                                 progress: waveforms.progress,
                                                 failure: waveforms.failure,
                                                 channelCount: waveforms.channelCount),
            selection: $reelSelection,
            visibleStart: $visibleStart,
            visibleDuration: $visibleDuration,
            // Read the LIVE AVPlayer clock, not the main-updated @Published
            // time: this is called from a 60 Hz timer, and the whole point of
            // that timer is to bypass SwiftUI's diffing.
            timeProvider: { engine.playerView?.currentTime().seconds ?? engine.currentTime },
            directionProvider: { engine.direction.rawValue },
            onSeek: { model.seek(to: $0) },
            onCut: { seconds in
                edit(store) { $0.cutReel(atCompositionOffset: Int((seconds * rate).rounded()), of: id) }
            },
            onTrimStart: { seconds in
                let frame = Int((seconds * rate).rounded())
                trim(store, at: frame, in: composition) { $0.trimStart(atCompositionOffset: frame, of: id) }
            },
            onTrimEnd: { seconds in
                let frame = Int((seconds * rate).rounded())
                trim(store, at: frame, in: composition) { $0.trimEnd(atCompositionOffset: frame, of: id) }
            },
            onDeleteReels: { indices in
                deleteReels(store, indices, of: id)
            },
            onSlipSound: { request in
                slipSound(store, request, of: id, rate: rate)
            },
            onMerge: { indices in
                edit(store) { $0.mergeReels(indices.sorted(), of: id) }
            },
            onMoveReel: { from, to in
                edit(store) { $0.moveReel(from: from, to: to, of: id) }
            },
            onMoveMarker: { markerID, reelLocalSeconds in
                edit(store) { store in
                    store.moveMarker(markerID, to: Int((reelLocalSeconds * rate).rounded()))
                    return nil
                }
            },
            onSelectReel: { index in
                selection = index.map { .reel(composition: id, index: $0) } ?? .composition(id)
            },
            onPlayPause: model.togglePlayPause,
            onShuttleReverse: model.shuttleReverse,
            onPause: model.pause,
            onShuttleForward: model.shuttleForward,
            onAddMarker: { seconds in
                guard let (reel, local) = reelAndLocalFrame(composition, at: seconds) else { return }
                edit(store) { store in
                    // FFOC is the safe default: RDD 52 only *recommends* it, so
                    // a stray one is never a conformance failure, and the
                    // marker inspector renames it in one click.
                    _ = store.addMarker(.ffoc, at: local, reel: reel, of: id)
                    return nil
                }
            },
            // Markers only exist under Bv2.1: InterOp has no marker asset at
            // all, so drawing the lane elsewhere would offer an edit that can
            // never be written.
            allowsMarkers: store.project.profile.allowsMarkers,
            onDropAsset: { assetID, reelIndex in
                // A drop past the last reel means "append", so make the reel
                // first and then place onto it.
                if reelIndex >= composition.reels.count {
                    edit(store) { $0.addReel(to: id) }
                }
                place(assetID: assetID,
                      reelIndex: min(reelIndex, max(0, store.project.composition(id).map { $0.reels.count - 1 } ?? 0)),
                      compositionID: id)
            },
            assetKindForID: { assetID in
                if let kind = store.project.assetPool.asset(id: assetID)?.kind { return kind }
                // A dragged subtitle SOURCE is a subtitle for aiming purposes,
                // so the lane check refuses it on picture/sound instead of
                // accepting the drop and failing afterwards.
                // A linked video and its sound are sources, not pool assets:
                // they go to the picture and sound slots wherever they are let go.
                if store.pictureSource(assetID) != nil { return .picture }
                if store.soundSource(assetID) != nil { return .sound }
                return store.project.subtitleSources.contains { $0.id == assetID }
                    ? .subtitle : nil
            },
            onDuplicateReel: { index in
                edit(store) { $0.duplicateReel(index, of: id) }
            },
            onRemoveReel: { index in
                deleteReels(store, [index], of: id)
            },
            onAddReel: {
                edit(store) { $0.addReel(to: id) }
            },
            // What each slot is, under the name the Bin gives it: the clips
            // carry it, and a hover or a click finds the Bin row (#30).
            reelEssences: composition.reels.map { store.project.essences(of: $0) },
            onHoverEssence: { [link = model.assetLink] in link.hover($0) },
            onSelectEssence: { [model] in model.assetLink.select($0, in: model) },
            onInspectEssence: { inspectEssence($0) })
        // Waveforms and reels are judged on dark, in every appearance: the
        // timeline's own bar included, on the dark panel grey.
        .background(Theme.panel)
        .environment(\.colorScheme, .dark)
    }

    /// The subtitle table, for the toolbar's tear-off. Built here rather than
    /// reached for inside the inspector so the detached window keeps working
    /// after the tab is re-docked.
    @ViewBuilder
    private var subtitleInspectorContent: some View {
        if let store = model.store {
            SubtitleInspector(
                sources: store.project.subtitleSources,
                cuesForSource: { store.track(for: $0)?.subtitles ?? [] },
                compositionOffset: { id in
                    guard let composition = owningComposition(store, of: id) else { return 0 }
                    return SubtitleTimebase.offset(forSourceID: id,
                                                   in: composition, store: store)
                },
                frameRate: FrameRate.closest(to: selectedComposition?.editRate ?? 24),
                selectedSourceID: $model.inspectedSubtitleSourceID,
                onSeek: { seconds in seekToCue(store, seconds: seconds) },
                onClose: nil)
        }
    }

    /// The CPL a subtitle source belongs to.
    ///
    /// Not "the selected CPL": a package carries one subtitle source per reel
    /// per version, and the inspector lists all of them. Measuring a source's
    /// reel offset against whichever CPL happened to be selected gives zero
    /// for every other version's cues — so clicking one seeked into the wrong
    /// composition, by a whole reel, with no sign anything was amiss.
    private func owningComposition(_ store: DCPProjectStore,
                                   of sourceID: UUID) -> DCPComposition? {
        guard let source = store.project.subtitleSources.first(where: { $0.id == sourceID })
        else { return selectedComposition }
        let owning: UUID?
        switch source.binding {
        case .reelLocal(let id, _): owning = id
        case .compositionTime: owning = source.compositionID
        }
        guard let owning,
              let composition = store.project.compositions.first(where: { $0.uuid == owning })
        else { return selectedComposition }
        return composition
    }

    /// Land on a cue: switch to its CPL when it belongs to another one, then
    /// seek. Selecting a line in the EN-FR list has to show EN-FR — otherwise
    /// you are checking one version's subtitle against another version's
    /// picture, which is the one mistake this app exists to prevent.
    private func seekToCue(_ store: DCPProjectStore, seconds: Double) {
        let owning = model.inspectedSubtitleSourceID.flatMap { owningComposition(store, of: $0) }
        // The first frame the cue is on, not the cue's raw seconds — those
        // usually fall a hair before that frame, and the playhead then sat on
        // the frame before the subtitle it was sent to.
        let rate = (owning ?? selectedComposition)?.editRate ?? 24
        let target = reelTimelineSeconds(showingCueStartingAt: seconds, editRate: rate)
        if let owning, owning.uuid != selectedCompositionID {
            model.openComposition(owning.uuid, seekingTo: target)
            return
        }
        model.seek(to: target)
    }

    private func subtitleLayers(_ store: DCPProjectStore) -> [SubtitleTimebase.Layer] {
        guard let composition = selectedComposition else { return [] }
        return SubtitleTimebase.layers(for: composition, store: store)
    }

    /// The playhead expressed as (reel, reel-local frame) — the domain every
    /// marker call wants, since markers are stored per reel.
    private var playheadReelOffset: (reel: Int, offset: Int)? {
        guard let composition = selectedComposition else { return nil }
        guard let found = reelAndLocalFrame(composition, at: engine.currentTime)
        else { return nil }
        return (reel: found.reel, offset: found.local)
    }

    /// The subtitle source covering the playhead right now.
    ///
    /// Resolved through the same `SubtitleTimebase` layers the overlay draws,
    /// so the inspector shows the track you are actually looking at rather
    /// than asking you which one you meant.
    private func sourceAtPlayhead(_ store: DCPProjectStore) -> UUID? {
        guard let composition = selectedComposition else { return nil }
        let now = engine.currentTime
        let layers = SubtitleTimebase.layers(for: composition, store: store)

        // A cue actually on screen wins; otherwise the track whose range
        // contains the playhead, so scrubbing a gap does not blank the panel.
        for layer in layers {
            for cue in layer.cues
            where PlayerMath.isCueOn(start: cue.startTime.seconds + layer.timeOffset,
                                     end: cue.endTime.seconds + layer.timeOffset, at: now) {
                return layer.id
            }
        }
        return layers.first { layer in
            guard let first = layer.cues.first, let last = layer.cues.last else { return false }
            return first.startTime.seconds + layer.timeOffset <= now + PlayerMath.cueTimeNoise
                && last.endTime.seconds + layer.timeOffset >= now - PlayerMath.cueTimeNoise
        }?.id
    }

    /// Flat (reel, marker) rows for the marker editor.
    private func markerRows(_ store: DCPProjectStore) -> [(reelIndex: Int, marker: DCPMarker)] {
        guard let id = selectedCompositionID else { return [] }
        return store.project.markers
            .filter { $0.compositionID == id }
            .flatMap { set in set.markers.map { (reelIndex: set.reelIndex, marker: $0) } }
    }

    private func markerFindings(_ store: DCPProjectStore) -> [Bv21MarkerRules.Finding] {
        guard let composition = selectedComposition else { return [] }
        return Bv21MarkerRules.validate(.init(
            compositionID: composition.uuid,
            contentKind: store.project.cplMetadata(for: composition.uuid).contentKind,
            reelDurations: composition.reels.map(\.durationEditUnits),
            markerSets: markerSets(store, of: composition.uuid),
            enforcesBv21: store.project.profile.enforcesBv21))
    }

    /// A marker's position in composition seconds, for seeking.
    private func markerTime(_ markerID: UUID, _ store: DCPProjectStore) -> Double? {
        guard let composition = selectedComposition else { return nil }
        let rate = max(composition.editRate, 1)
        let offsets = composition.reelOffsets
        for set in store.project.markers where set.compositionID == composition.uuid {
            guard let marker = set.markers.first(where: { $0.id == markerID }),
                  offsets.indices.contains(set.reelIndex) else { continue }
            return reelTimelineSeconds(ofFrame: offsets[set.reelIndex] + marker.offsetEditUnits, editRate: rate)
        }
        return nil
    }

    private func markerSets(_ store: DCPProjectStore, of compositionID: UUID) -> [Int: [DCPMarker]] {
        var result: [Int: [DCPMarker]] = [:]
        for set in store.project.markers where set.compositionID == compositionID {
            result[set.reelIndex, default: []].append(contentsOf: set.markers)
        }
        return result
    }

    /// Which reel a composition time falls in, and how far into it — the
    /// domain every marker call wants.
    private func reelAndLocalFrame(_ composition: DCPComposition,
                                   at seconds: Double) -> (reel: Int, local: Int)? {
        let frame = Int((seconds * max(composition.editRate, 1)).rounded())
        for (index, offset) in composition.reelOffsets.enumerated() {
            let end = offset + composition.reels[index].durationEditUnits
            if frame < end { return (index, frame - offset) }
        }
        return nil
    }

    /// One undo snapshot per edit, then redraw, then re-sync the timebase.
    /// Errors are surfaced rather than dropped: a refused merge that says
    /// nothing looks like a broken button.
    /// A trim is one undoable edit, and says what it took with it.
    private func trim(_ store: DCPProjectStore, at frame: Int, in composition: DCPComposition,
                      _ change: (DCPProjectStore) -> DCPProjectStore.TrimReport?) {
        // At either end there is nothing to delete; don't leave an undo step.
        let total = composition.reels.reduce(0) { $0 + $1.durationEditUnits }
        guard frame > 0, frame < total else { return }
        store.snapshotForUndo()
        guard let report = change(store) else { return }
        announce(report, of: composition.uuid)
    }

    /// Delete whole reels (⌫ on the timeline, Remove Reel in its menu): one
    /// undoable edit that says what went with the picture, like a trim.
    private func deleteReels(_ store: DCPProjectStore, _ indices: [Int], of compositionID: UUID) {
        guard let reels = store.project.composition(compositionID)?.reels,
              indices.contains(where: { reels.indices.contains($0) }) else { return }
        store.snapshotForUndo()
        guard let report = store.deleteReels(indices, of: compositionID) else { return }
        // The numbers that were selected now name other reels, or none.
        reelSelection = []
        announce(report, of: compositionID)
    }

    /// Slide the sound under the picture (⌥← / ⌥→, ⌘-drag in the SOUND lane,
    /// Slip Sound…): one undoable edit, and a message that says what moved or
    /// why nothing did. The edit is tried on a copy of the project first, so
    /// that a slip the sound files refuse leaves no step on the undo stack.
    private func slipSound(_ store: DCPProjectStore, _ request: SoundSlipRequest,
                           of compositionID: UUID, rate: Double) {
        if case .ask(let reels) = request {
            guard let frames = SoundSlipPrompt.askFrames(), frames != 0 else { return }
            slipSound(store, .reels(reels, frames: frames), of: compositionID, rate: rate)
            return
        }
        func run(_ target: DCPProjectStore) -> DCPProjectStore.SoundSlipReport? {
            switch request {
            case .reels(let reels, let frames):
                return target.slipSound(later: frames, reels: reels, of: compositionID)
            case .from(let seconds, let frames):
                return target.slipSound(later: frames, fromCompositionOffset: Int((seconds * rate).rounded()),
                                        of: compositionID)
            case .ask:
                return nil
            }
        }
        let trial = run(DCPProjectStore(project: store.project))
        guard let trial, trial.applied != 0 else {
            model.warn(SoundSlipMessage.text(for: trial).text)
            return
        }
        store.snapshotForUndo()
        let report = run(store)
        // A reel cut on the way renumbers the reels after it.
        if report?.cutFirst == true { reelSelection = [] }
        // The sound is heard where it now is only once the player has read
        // the composition again.
        model.followReelEdit(of: compositionID)
        model.show(SoundSlipMessage.text(for: report).text, duration: 6)
    }

    /// After a trim or a deletion: redraw, re-sync the timebase, reload the
    /// player and tell the operator what the edit took with it.
    private func announce(_ report: DCPProjectStore.TrimReport, of compositionID: UUID) {
        // What the composition plays has changed: the player is given it
        // again, not the new timebase alone.
        model.followReelEdit(of: compositionID)
        let removed = "\(report.removedFrames)", shifted = "\(report.subtitleTracksShifted)"
        let cues = "\(report.cuesDropped)", markers = "\(report.markersDropped)"
        let mxfs = "\(report.passthroughUntouched)"
        var parts = [String(localized: "\(removed) frames deleted.")]
        if report.subtitleTracksShifted > 0 {
            parts.append(String(localized: "Subtitles moved earlier with the picture: \(shifted) tracks."))
        }
        if report.cuesDropped > 0 {
            parts.append(String(localized: "\(cues) subtitles in the deleted part were removed."))
        }
        if report.markersDropped > 0 {
            parts.append(String(localized: "\(markers) markers in the deleted part were removed."))
        }
        if report.passthroughUntouched > 0 {
            parts.append(String(localized: "\(mxfs) subtitle MXFs can't be re-timed and were left as they are."))
        }
        model.show(parts.joined(separator: " "), duration: 8)
    }

    private func edit(_ store: DCPProjectStore,
                      _ change: (DCPProjectStore) -> DCPReelEditing.EditError?) {
        store.snapshotForUndo()
        if let error = change(store) {
            model.warn(error.localizedDescription)
            return
        }
        model.markDirty()
        model.syncPlaybackTimebase(boundaries: model.document?.dcpReelBoundaries ?? [])
    }

    private func place(assetID: UUID, reelIndex: Int, compositionID: UUID) {
        guard let store = model.store else { return }
        // A WAV becomes a sound asset through Import Audio. A drop opens it for
        // this reel — the wrapped file goes there and nowhere else — instead
        // of failing with "can't go on this reel".
        if let asset = store.project.assetPool.asset(id: assetID),
           asset.kind == .sound, !asset.canPlaceOnReel {
            let reelCount = store.project.composition(compositionID)?.reels.count ?? 0
            model.importSound(of: asset, placingOn: reelIndex < reelCount
                ? ReelPlacementTarget(compositionID: compositionID, reelIndex: reelIndex) : nil)
            return
        }
        store.snapshotForUndo()
        // Placing onto the reel just past the end means "make it": the Bin
        // offers reel 1 of a CPL that has none, and a drop past the last reel
        // in the timeline appends.
        let reelCount = store.project.composition(compositionID)?.reels.count ?? 0
        if reelIndex == reelCount, let error = store.addReel(to: compositionID) {
            model.warn(error.localizedDescription)
            return
        }
        // A pool asset or a subtitle source — the Bin drags both and both carry
        // a bare id, so the store decides which it is.
        if store.placeDraggedItem(assetID, onReel: reelIndex, of: compositionID) {
            model.markDirty()
            // The reel's duration comes from the asset that was just placed,
            // so the transport's reel map is stale until it is recomputed.
            model.syncPlaybackTimebase(boundaries: model.document?.dcpReelBoundaries ?? [])
            // What the CPL plays changed: the player takes it, as after an
            // assignment in the Composition tab — and a new project's CPL,
            // given its first asset here, opens with no "Play This CPL".
            model.reloadCompositionPlaybackIfPlaying(compositionID)
        } else {
            model.warn(String(localized: "That asset can't go on this reel."))
        }
    }

    /// Click a finding, land on what it is about.
    private func navigate(_ finding: DCPFindings.Finding) {
        // A subtitle content finding is about a track, not a reel — select the
        // source so the inspector shows it and "Edit in AlphaSUB…" is one
        // gesture away. Checked first because these findings often carry a
        // composition too, and landing on the CPL would bury the actual
        // offender.
        if let sourceID = finding.sourceID {
            selection = .source(sourceID)
            return
        }
        guard let compositionID = finding.compositionID else { return }
        if let reel = finding.reelIndex {
            selection = .reel(composition: compositionID, index: reel)
            reelSelection = [reel]
            centreTab = .timeline
        } else {
            selection = .composition(compositionID)
        }
    }

    /// The package profile, always on screen and always changeable.
    ///
    /// InterOp / SMPTE 429 / SMPTE Bv2.1. It was previously a two-way
    /// InterOp-or-SMPTE readout buried in the inspector, which is wrong twice
    /// over: "SMPTE" alone does not say whether Bv2.1 applies, and the profile
    /// is the single fact that decides what everything else in the package
    /// must look like.
    @ViewBuilder
    private var profileBadge: some View {
        if let store = model.store {
            DCPProfileBadge(profile: store.project.profile) { newProfile in
                changeProfile(to: newProfile, store)
            }
        }
    }

    /// Switching away from Bv2.1 discards markers, because neither InterOp nor
    /// plain SMPTE authors a marker track here. That is destructive, so it is
    /// confirmed rather than done silently.
    private func changeProfile(to profile: DCPProfile, _ store: DCPProjectStore) {
        let losing = store.markersLost(switchingTo: profile)
        guard losing == 0 else {
            pendingProfile = profile
            markersAtRisk = losing
            return
        }
        applyProfile(profile, store)
    }

    private func applyProfile(_ profile: DCPProfile, _ store: DCPProjectStore) {
        store.snapshotForUndo()
        store.setProfile(profile)
        model.markDirty()
    }

    private var selectedComposition: DCPComposition? {
        guard let id = selectedCompositionID else { return nil }
        return model.store?.project.compositions.first { $0.uuid == id }
    }

    /// Which composition the centre pane should edit. Selecting a reel implies
    /// its composition, so the editor does not blank out as you move down the
    /// outline.
    private var selectedCompositionID: UUID? {
        switch selection {
        case .composition(let id):     return id
        case .reel(let id, _):         return id
        case .source(let id):
            // A source that is bound to a reel implies which CPL is in view.
            return model.store?.project.subtitleSource(id)?.binding.compositionID
                ?? model.store?.project.compositions.first?.uuid
        case nil:
            return model.store?.project.compositions.first?.uuid
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            if model.isLoaded {
                profileBadge

                // No Package Name button: the naming helper opens from the
                // name it fills — the tag beside a CPL's title and beside the
                // package's name in the outline (cobaltfilms/AlphaSub#16). ⇧⌘N stays in the
                // Window menu.

                // No Subtitle Inspector button: its tab appears in the
                // inspector when there are subtitles, and that is enough.
                // The QC matrix is in the status bar: SwiftUI left it out of
                // the window toolbar.

                // The console's primary button, in the accent: the one action
                // the whole window leads to.
                Button {
                    model.requestExport()
                } label: {
                    Label("Export DCP", systemImage: "shippingbox")
                        .labelStyle(.titleAndIcon)
                        .fixedSize()
                }
                .buttonStyle(.console(.primary, height: 24))
                .help("Build a DCP package from this project")
            }
        }
    }
}

// MARK: - The window's selection

/// What the window has selected: a CPL (its tab, its line in the list), a
/// reel (the timeline), a subtitle source (a finding). Named after the
/// navigator's outline of CPLs, which is gone.
enum OutlineSelection: Hashable {
    case composition(UUID)
    case reel(composition: UUID, index: Int)
    case source(UUID)
}

// MARK: - Inspector

private struct InspectorPane: View {
    @ObservedObject var model: AlphaDCPModel
    @ObservedObject var panels: DetachedPanelController
    let selection: OutlineSelection?
    @Binding var tab: InspectorTab
    /// The tab the operator last chose. Shown when a project is opened, if
    /// that project has it — not later, when it appears while the operator
    /// works in another tab.
    var rememberedTab: () -> InspectorTab = { .metadata }
    /// A tab chosen by the operator, to remember. Not called for a stand-in:
    /// a tab that is not there (no subtitles in this project, not Bv2.1) is
    /// stood in for, and the choice is kept for the next project opened.
    var onChooseTab: (InspectorTab) -> Void = { _ in }
    /// Folds the pane to the window's trailing edge. Owned by the host, which
    /// is the only thing that knows this pane sits in a split view at all — a
    /// torn-off copy in its own window passes a no-op.
    var onCollapse: () -> Void = {}
    /// Everything the subtitle tab needs, resolved by the host so this view
    /// does not have to know how cues are found.
    let subtitleSources: [DCPSubtitleSource]
    let cuesForSource: (UUID) -> [Subtitle]
    /// Cue time → composition time, for the Subtitle tab's seek.
    var compositionOffset: (UUID) -> Double = { _ in 0 }
    let frameRate: FrameRate
    @Binding var inspectorSourceID: UUID?
    /// Which subtitle source the playhead is currently inside. Asked for by
    /// the Subtitles tab alone, inside `PlayheadObserving`: the pane itself
    /// is not rebuilt as the playhead moves.
    let sourceAtPlayhead: () -> UUID?
    let onSeek: (Double) -> Void

    // Markers. Resolved by the host so this view never reaches into the store.
    let markerRows: [(reelIndex: Int, marker: DCPMarker)]
    let reelDurations: [Int]
    let editRate: Double
    let markerFindings: [Bv21MarkerRules.Finding]
    /// The playhead as (reel, reel-local frames), so Add opens where the user
    /// is looking rather than at reel 1 frame 1. Asked for by the Markers tab
    /// alone, inside `PlayheadObserving`.
    let playheadReelOffset: () -> (reel: Int, offset: Int)?
    let onAddMarker: (DCPMarkerLabel, Int, Int, String?) -> Void
    let onDeleteMarker: (UUID) -> Void
    let onMoveMarker: (UUID, Int) -> Void
    let onAutoPlaceMarkers: (Bool) -> Void
    let onSelectMarker: (UUID) -> Void
    /// Cross-CPL marker actions (same essence on every CPL).
    let compositionCount: Int
    let onAutoPlaceAllMarkers: (Bool) -> Void
    let onDuplicateMarkersToAll: (Bool) -> Void
    /// Credits detection: a ticked proposal is a marker in the film. Each call
    /// is one undo step.
    var onSetDetectedMarkers: ([CreditsPlacement]) -> [(placed: UUID?, displaced: CreditsDisplaced)] = { _ in [] }
    var onUnsetDetectedMarkers: ([(id: UUID, displaced: CreditsDisplaced)]) -> Void = { _ in }

    /// Resolved live rather than captured. A detached panel's content builder
    /// is re-invoked when the project changes, and a `let store` would make
    /// that rebuild produce the *previous* project's store — the panel would
    /// keep showing, and editing, a document the app no longer has open.
    private var store: DCPProjectStore? { model.store }

    /// The audio meters, when the operator has put them at the bottom of
    /// this pane (#24). The pane holds them; only the meter panel observes
    /// them.
    @AppStorage(PanelVisibilityKey.audioMeters) private var showAudioMeters = false
    @AppStorage(PanelVisibilityKey.audioMetersPlacement) private var meterPlacement: AudioMeterPlacement = .default
    @Environment(\.openWindow) private var openWindow
    /// The pane's height, so the meters never take more than 45 % of it.
    @State private var paneHeight: CGFloat = 0

    enum InspectorTab: String, CaseIterable, Identifiable {
        case metadata = "Metadata"
        case subtitles = "Subtitles"
        case reformat = "Reformat"
        case inspect = "Inspect"
        case markers = "Markers"
        var id: String { rawValue }
    }

    /// Markers only exist under Bv2.1, so the tab does not exist otherwise —
    /// offering an editor for something that cannot be written is worse than
    /// not offering it.
    ///
    /// The subtitle inspector likewise exists only when a composition has
    /// subtitles to inspect (Paul, 2026-11-10): with none, the tab was an
    /// empty table with a search field and a column header over nothing.
    ///
    /// Reformat exists while the project holds a subtitle with cues — on a
    /// reel or not: a subtitle still in the Assets can be given its look
    /// before it is placed. A fact about the project, not about the
    /// selection, so the chip row does not move on every click; with nothing
    /// selected the tab says what to select.
    private var availableTabs: [InspectorTab] {
        let allowsMarkers = store?.project.profile.allowsMarkers ?? false
        let hasSubtitles = store?.project.hasSubtitlesInAComposition ?? false
        let hasCuesToReformat = store.map { store in
            store.project.subtitleSources.contains {
                store.track(for: $0.id)?.subtitles.isEmpty == false
            }
        } ?? false
        return InspectorTab.allCases.filter {
            ($0 != .markers || allowsMarkers) && ($0 != .subtitles || hasSubtitles)
                && ($0 != .reformat || hasCuesToReformat)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            PaneTabBar(tabs: availableTabs.map(paneTab)) {
                DetachButton(isDetached: panels.isDetached(tab.rawValue)) {
                    toggleDetach(tab)
                }
                PaneCollapseButton(edge: .trailing, isCollapsed: false,
                                   title: "Inspector", titleText: "Inspector",
                                   action: onCollapse)
            }

            // A detached tab shows a placeholder rather than nothing, so it is
            // obvious where the content went and how to get it back.
            if panels.isDetached(tab.rawValue) {
                ContentUnavailableView {
                    // The tab's name is a catalog key too; interpolated raw it
                    // put an English word in a translated sentence.
                    let tabName = Bundle.main.localizedString(forKey: tab.rawValue, value: nil, table: nil)
                    Label("\(tabName) is in its own window",
                          systemImage: "macwindow.on.rectangle")
                } actions: {
                    Button("Bring It Back") { panels.reattach(id: tab.rawValue) }
                }
            } else {
                switch tab {
                case .metadata:  metadataTab
                case .subtitles: subtitlesTab
                case .reformat:  reformatTab
                case .inspect:   inspectTab
                case .markers:   markersTab
                }
            }
            if showAudioMeters, meterPlacement == .inspector,
               !panels.isDetached(PlayerArea.metersPanelID) {
                Hairline()
                AudioMeterPanel(bridge: model.audioMeters, solo: model.monitorSolo, axis: .horizontal,
                                openRouting: openRouting,
                                onDetach: AudioMeterPanel.detachAction(panels: panels, model: model,
                                                                       openRouting: openRouting),
                                maxHeight: paneHeight > 0
                                    ? AudioMeterPanel.horizontalLimit(paneHeight: paneHeight) : .infinity,
                                readAllChannels: { model.readAllChannels() })
                    .padding(8)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .background(Theme.panel)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { paneHeight = $0 }
        // Never leave the pane showing a tab that has gone away — switching
        // off Bv2.1 removes Markers, and tearing a tab off leaves it disabled.
        .onChange(of: availableTabs) { _, _ in reconcileTab() }
        // Whoever set the tab, the pane never shows one this project lacks.
        .onChange(of: tab) { _, _ in reconcileTab() }
        .onChange(of: model.store.map(ObjectIdentifier.init)) { _, opened in
            guard opened != nil else { return }
            tab = LayoutTab.restored(rememberedTab(), available: availableTabs, fallback: .metadata)
        }
        .onAppear { reconcileTab() }
        .onChange(of: panels.detached) { _, _ in
            if panels.isDetached(tab.rawValue),
               let next = availableTabs.first(where: { !panels.isDetached($0.rawValue) }) {
                tab = next
            }
        }
    }

    private func openRouting() {
        AudioMeterCommands.openRouting { openWindow(id: $0) }
    }

    /// A stand-in for a tab that has gone. Never a jump back to a remembered
    /// tab: that happens only when a project is opened (the host).
    private func reconcileTab() {
        tab = LayoutTab.standIn(for: tab, available: availableTabs, fallback: .metadata)
    }

    // MARK: Tabs

    @ViewBuilder
    private var metadataTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if !model.migrationWarnings.isEmpty {
                    MigrationWarnings(warnings: model.migrationWarnings)
                }
                // The full ST 429-7/-16 editor, not a read-only summary:
                // editing metadata on a DCP you did not create is one of the
                // things AlphaDCP exists to do. `updateCPLMetadata` is what
                // makes edits land — without it the editor's default is a
                // silent no-op.
                if let store {
                    CPLMetadataEditor(store: store, model: model,
                                      // Per composition: the selected CPL's
                                      // own metadata, not the project's first.
                                      mutateMetadata: { change in
                                          store.updateCPLMetadata(
                                              for: model.selectedComposition?.uuid, change)
                                      })

                    if case .source(let id) = selection,
                       let source = store.project.subtitleSource(id) {
                        SourceDetail(source: source)
                    }
                }
            }
            .padding()
        }
    }

    @ViewBuilder
    private var markersTab: some View {
        PlayheadObserving(engine: model.playbackEngine) { markerEditor }
    }

    private var markerEditor: some View {
        MarkerEditor(markers: markerRows,
                     reelDurations: reelDurations,
                     editRate: editRate,
                     allowsMarkers: store?.project.profile.allowsMarkers ?? false,
                     findings: markerFindings,
                     onAdd: onAddMarker,
                     onDelete: onDeleteMarker,
                     onMove: onMoveMarker,
                     onAutoPlace: onAutoPlaceMarkers,
                     onSelect: onSelectMarker,
                     compositionCount: compositionCount,
                     onAutoPlaceAll: onAutoPlaceAllMarkers,
                     onDuplicateToAll: onDuplicateMarkersToAll,
                     playhead: playheadReelOffset(),
                     credits: model.creditsDetection,
                     isFeature: (store?.project.cplMetadata(for: model.selectedComposition?.uuid).contentKind.lowercased() ?? "feature") == "feature",
                     onDetectCredits: { options, tail, head in
                         guard let composition = model.selectedComposition, let project = store?.project
                         else { return }
                         model.creditsDetection.start(options: options, tailMinutes: tail, headMinutes: head,
                                                      composition: composition, project: project,
                                                      contentKeys: model.contentKeys)
                     },
                     onSetDetectedMarkers: onSetDetectedMarkers,
                     onUnsetDetectedMarkers: onUnsetDetectedMarkers,
                     onSeekToFrame: { frame in
                         model.seek(to: reelTimelineSeconds(ofFrame: frame, editRate: editRate))
                     })
            // Proposals describe one composition cut one way; another CPL, or
            // a re-timed reel, makes them wrong.
            .onChange(of: model.selectedComposition.map(CreditsDetectionStore.identity(of:))) { _, identity in
                model.creditsDetection.invalidate(unless: identity)
            }
    }

    /// Everything about the row selected in the Assets bin.
    @ViewBuilder
    private var inspectTab: some View {
        if let store {
            AssetInspector(store: store, model: model)
        }
    }

    /// The view takes the model and nothing else. Everything it shows — the
    /// store, the target, the survey — it resolves in its own body, because a
    /// torn-off copy of this pane is built once and its `let`s stay what they
    /// were at that moment.
    @ViewBuilder
    private var reformatTab: some View {
        if store != nil {
            SubtitleReformatView(model: model)
        }
    }

    @ViewBuilder
    private var subtitlesTab: some View {
        PlayheadObserving(engine: model.playbackEngine) {
            SubtitleInspector(sources: subtitleSources,
                              cuesForSource: cuesForSource,
                              compositionOffset: compositionOffset,
                              frameRate: frameRate,
                              selectedSourceID: $inspectorSourceID,
                              sourceAtPlayhead: sourceAtPlayhead(),
                              onSeek: onSeek,
                              onClose: nil)
        }
    }

    /// One tab, for its chip and for the bar's "All Tabs" menu alike.
    /// Extracted because the inline form made the type-checker give up on the
    /// surrounding HStack.
    private func paneTab(_ candidate: InspectorTab) -> PaneTab {
        let isOut = panels.isDetached(candidate.rawValue)
        return PaneTab(title: candidate.rawValue,
                       isSelected: candidate == tab,
                       isDisabled: isOut,
                       help: isOut ? "Open in its own window" : candidate.rawValue) {
            tab = candidate
            onChooseTab(candidate)
        }
    }

    private func toggleDetach(_ tab: InspectorTab) {
        guard !panels.isDetached(tab.rawValue) else {
            panels.reattach(id: tab.rawValue)
            return
        }
        switch tab {
        case .metadata:
            panels.detach(id: tab.rawValue, title: String(localized: "CPL Metadata"),
                          defaultSize: CGSize(width: 460, height: 720),
                          invalidation: model.storeChanged) {
                metadataTab
            }
        case .subtitles:
            // Wider by default: four timecode columns plus the text simply do
            // not fit a sidebar, which is what put this panel in its own
            // window in the first place.
            panels.detach(id: tab.rawValue, title: String(localized: "Subtitle Inspector"),
                          defaultSize: CGSize(width: 820, height: 560),
                          invalidation: model.storeChanged) {
                subtitlesTab
            }
        case .reformat:
            panels.detach(id: tab.rawValue, title: String(localized: "Reformat Subtitles"),
                          defaultSize: CGSize(width: 460, height: 720),
                          invalidation: model.storeChanged) {
                reformatTab
            }
        case .inspect:
            panels.detach(id: tab.rawValue, title: String(localized: "Inspect"),
                          defaultSize: CGSize(width: 460, height: 680),
                          invalidation: model.storeChanged) {
                inspectTab
            }
        case .markers:
            panels.detach(id: tab.rawValue, title: String(localized: "Markers"),
                          defaultSize: CGSize(width: 620, height: 520),
                          invalidation: model.storeChanged) {
                markersTab
            }
        }
    }
}

private struct MigrationWarnings: View {
    let warnings: [String]

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(warnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text("Migration notes").font(.headline)
        }
    }
}

private struct SourceDetail: View {
    let source: DCPSubtitleSource

    var body: some View {
        GroupBox {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow { Text("Name").foregroundStyle(.secondary); Text(source.name) }
                GridRow { Text("Language").foregroundStyle(.secondary)
                          Text(source.language.isEmpty ? "—" : source.language) }
                GridRow { Text("Cues").foregroundStyle(.secondary)
                          Text(verbatim: "\(source.cachedCueCount)") }
                GridRow { Text("Binding").foregroundStyle(.secondary)
                          Text(bindingLabel) }
                if let size = source.style.sizePoints {
                    GridRow { Text("Font size").foregroundStyle(.secondary); Text(verbatim: "\(size)") }
                }
                if let colour = source.style.colorAARRGGBB {
                    // Shown verbatim, not prettified: the exact string is what
                    // reaches the XML, and seeing it is how you catch a
                    // mangled import.
                    GridRow { Text("Colour").foregroundStyle(.secondary)
                              Text(colour).monospaced() }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text("Subtitle source").font(.headline)
        }
    }

    private var bindingLabel: String {
        switch source.binding {
        case .compositionTime:
            return String(localized: "Composition time")
        case .reelLocal(_, let index):
            return String(localized: "Reel \(index + 1) (reel-local)")
        }
    }
}

// MARK: - Validation strip

private struct ValidationStrip: View {
    let findings: [Bv21MarkerRules.Finding]

    private var errors: Int { findings.filter { $0.severity == .error }.count }
    private var warnings: Int { findings.filter { $0.severity == .warning }.count }

    var body: some View {
        HStack(spacing: 12) {
            Label {
                Text(errors == 0
                     ? "Bv2.1"
                     : errors == 1 ? "Bv2.1 — 1 error" : "Bv2.1 — \(errors) errors")
            } icon: {
                Image(systemName: errors == 0 ? "checkmark.seal.fill" : "xmark.seal.fill")
            }
            .foregroundStyle(errors == 0 ? DCPPalette.conformant : DCPPalette.error)

            if warnings > 0 {
                Label(warnings == 1 ? "1 warning" : "\(warnings) warnings",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(DCPPalette.warning)
            }

            Divider().frame(height: 14)

            if let first = findings.first {
                // The clause is shown so the claim is checkable against the
                // standard rather than taken on our word.
                Text("\(first.clause) — \(first.message)")
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(.secondary)
            } else {
                Text("No marker conformance issues.").foregroundStyle(.secondary)
            }
            Spacer()
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }
}

/// Rebuilds its content as the playhead moves — and nothing around it does.
/// What reads the playhead as it renders goes in here (the inspector's
/// Subtitles and Markers tabs); the window itself does not observe the engine
/// (see `AlphaDCPContentView.engine`).
private struct PlayheadObserving<Content: View>: View {
    @ObservedObject var engine: PlaybackEngine
    @ViewBuilder var content: () -> Content

    var body: some View { content() }
}
