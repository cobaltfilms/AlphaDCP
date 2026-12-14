import SwiftUI
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPNaming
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
    }

    @State private var selection: OutlineSelection?

    /// Navigator tab. The Bin is reference material you glance at, so it lives
    /// beside the outline rather than taking workspace away from the timeline.
    @State private var navigatorTab: NavigatorTab = .compositions
    /// Which centre pane is showing. The timeline is the default because
    /// reel editing on a timeline is the thing this app has and easyDCP doesn't.
    @State private var centreTab: CentreTab = .timeline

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

    @State private var reelSelection: Set<Int> = []
    @State private var visibleStart: Double = 0
    @State private var visibleDuration: Double = 0   // 0 = fit all

    enum NavigatorTab: String, CaseIterable { case compositions = "Compositions", assets = "Assets" }
    /// "Composition", not "Reels". The pane edits a CPL — its title, its
    /// language, its reels and what each reel carries — and calling it after
    /// one of the things inside it sent people looking for composition
    /// settings somewhere else.
    enum CentreTab: String, CaseIterable {
        case timeline = "Timeline", reels = "Composition", qc = "Quality Control"
    }
    /// The Quality Control tab's tear-off id.
    static let qcPanelID = "centre.qc"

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
        .toolbar { toolbar }
        // Same treatment as AlphaSub's: a banner at the bottom of the window,
        // self-clearing, tap to dismiss. It was a pill in the toolbar, where it
        // competed with the controls, truncated, and stayed until something
        // else replaced it.
        .overlay(alignment: .bottom) {
            if let message = model.message {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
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
                .onTapGesture { model.message = nil }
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

    // MARK: Loaded document

    @ViewBuilder
    private func loaded(_ store: DCPProjectStore) -> some View {
        VStack(spacing: 0) {
            HSplitView {
                CollapsiblePane(edge: .leading, title: "Navigator",
                                titleText: "Navigator",
                                isCollapsed: $navigatorCollapsed) {
                    navigator(store)
                        .frame(minWidth: 220, idealWidth: 260)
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
                            .frame(minHeight: 180, idealHeight: 260)
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                            .clipped()
                    }
                }
                .frame(minWidth: 420)

                CollapsiblePane(edge: .trailing, title: "Inspector",
                                titleText: "Inspector",
                                isCollapsed: $inspectorCollapsed) {
                    InspectorPane(
                        model: model, panels: panels, selection: selection,
                        tab: $inspectorTab,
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
                            model.playbackEngine.seek(to: seconds)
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
                        .frame(minWidth: 280, idealWidth: 320)
                }
            }
            Hairline()
            FindingsHost(store: store, onNavigate: navigate, accessory: AnyView(
                // The QC matrix of this project's DCP, every family by name;
                // a click shows the Quality Control tab.
                DCPQCMatrixView(session: .shared, model: model, jobs: model.jobs, height: 22) {
                    centreCollapsed = false
                    centreTab = .qc
                }))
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
        }
        // Clicking an essence slot in the CPL tree asks the same question the
        // Bin's rows do — "what IS this file?" — so it answers it in the same
        // place, instead of making the operator find the row again under
        // Assets. The slot knows a path; `pooledID` turns that into the Bin's
        // asset, which is the id the Inspect tab already speaks.
        .onChange(of: selection) { _, new in
            guard case .asset(_, let id) = new else { return }
            model.selectedBinItemID = id
        }
        // Clicking a row in the Assets bin is the gesture that asks "what is
        // this?" — so it opens the answer, rather than leaving the user to
        // find a tab on the far side of the window. Not when the tab has been
        // torn off into its own window: it is already on screen there.
        .onChange(of: model.selectedBinItemID) { _, id in
            guard id != nil, navigatorTab == .assets || selection.isAsset,
                  !panels.isDetached(InspectorPane.InspectorTab.inspect.rawValue)
            else { return }
            // Except from Reformat, when the row is a subtitle: there the
            // click chooses what to reformat next, and being sent to Inspect
            // on every change of target made the tab unusable. Nothing ever
            // switches TO Reformat.
            if !AlphaDCPModel.inspectorStaysOnReformat(
                showingReformat: inspectorTab == .reformat, selecting: id, in: model.store,
                preferredCompositionID: model.selectedComposition?.uuid) {
                inspectorTab = .inspect
            }
            // A folded inspector would swallow the answer silently, and the
            // click would read as "nothing happened". Asking to see something
            // is reason enough to unfold the pane it appears in.
            inspectorCollapsed = false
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
        .sheet(isPresented: $model.showingNamingHelper) {
            ISDCFNamingSheet(naming: model.naming,
                             standard: store.project.standard,
                             fallbackTitle: selectedComposition?.title ?? "Untitled",
                             allowsVersionFile: store.project.canBeVersionFile)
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
                            bitRate: store.project.packaging.pictureBitRate,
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
                })) { EmptyView() }

            switch navigatorTab {
            case .compositions:
                PackageOutline(model: model, store: store, selection: $selection,
                               onAddComposition: { addComposition(store) },
                               onMoveComposition: { from, to in
                                   store.snapshotForUndo()
                                   store.moveComposition(from: from, to: to)
                                   model.markDirty()
                               },
                               onRemoveComposition: { id in
                                   store.snapshotForUndo()
                                   store.removeComposition(id)
                                   model.markDirty()
                                   if selectedCompositionID == id {
                                       selection = store.project.compositions.first
                                           .map { .composition($0.uuid) }
                                   }
                               },
                               onDuplicateComposition: { model.duplicateComposition($0) },
                               onEditSubtitles: { model.editCompositionSubtitlesInAlphaSub(compositionUUID: $0) },
                               onOpenPackageInAlphaSub: model.hasPackageToOpenInAlphaSub
                                   ? { model.openPackageInAlphaSub() } : nil)
                    .scrollContentBackground(.hidden)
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
                    // Quality Control can float in its own window, as the
                    // inspector's tabs can (owner, 2026-11-17).
                    if centreTab == .qc {
                        DetachButton(isDetached: panels.isDetached(Self.qcPanelID)) {
                            if panels.isDetached(Self.qcPanelID) {
                                panels.reattach(id: Self.qcPanelID)
                            } else {
                                panels.detach(id: Self.qcPanelID, title: String(localized: "Quality Control"),
                                              defaultSize: CGSize(width: 640, height: 460)) {
                                    QCWindowView(session: .shared, model: model)
                                }
                            }
                        }
                        .help(String(localized: "Open in its own window"))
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

            Group {
                if centreTab == .qc {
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
                } else if let composition = selectedComposition {
                    switch centreTab {
                    case .timeline, .qc:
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
                    ContentUnavailableView("Select a composition",
                                           systemImage: "film.stack",
                                           description: Text("Choose a CPL to lay out its reels."))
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
            onSeek: { engine.seek(to: $0) },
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
            onPlayPause: engine.togglePlayPause,
            onShuttleReverse: engine.shuttleReverse,
            onPause: engine.pause,
            onShuttleForward: engine.shuttleForward,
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
                edit(store) { $0.removeReel(index, of: id) }
            },
            onAddReel: {
                edit(store) { $0.addReel(to: id) }
            })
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
        model.playbackEngine.seek(to: target)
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
        model.markDirty()
        model.syncPlaybackTimebase(boundaries: model.document?.dcpReelBoundaries ?? [])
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
        model.message = parts.joined(separator: " ")
    }

    private func edit(_ store: DCPProjectStore,
                      _ change: (DCPProjectStore) -> DCPReelEditing.EditError?) {
        store.snapshotForUndo()
        if let error = change(store) {
            model.message = error.localizedDescription
            return
        }
        model.markDirty()
        model.syncPlaybackTimebase(boundaries: model.document?.dcpReelBoundaries ?? [])
    }

    /// The model owns the recipe (New Project uses it too); the outline only
    /// moves its own selection to the result.
    private func addComposition(_ store: DCPProjectStore) {
        guard let id = model.addComposition() else { return }
        selection = .composition(id)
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
            model.message = error.localizedDescription
            return
        }
        // A pool asset or a subtitle source — the Bin drags both and both carry
        // a bare id, so the store decides which it is.
        if store.placeDraggedItem(assetID, onReel: reelIndex, of: compositionID) {
            model.markDirty()
            // The reel's duration comes from the asset that was just placed,
            // so the transport's reel map is stale until it is recomputed.
            model.syncPlaybackTimebase(boundaries: model.document?.dcpReelBoundaries ?? [])
        } else {
            model.message = String(localized: "That asset can't go on this reel.")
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
        case .asset(let id, _):        return id
        case nil:
            return model.store?.project.compositions.first?.uuid
        }
    }

    /// Recomputed on every redraw. The rules are pure and operate on a handful
    /// of integers, so this is cheap — and being cheap is what allows it to be
    /// always-on rather than a button.
    private func findings(for store: DCPProjectStore) -> [Bv21MarkerRules.Finding] {
        store.project.compositions.flatMap { composition -> [Bv21MarkerRules.Finding] in
            var markerSets: [Int: [DCPMarker]] = [:]
            for set in store.project.markers where set.compositionID == composition.uuid {
                markerSets[set.reelIndex, default: []].append(contentsOf: set.markers)
            }
            return Bv21MarkerRules.validate(.init(
                compositionID: composition.uuid,
                contentKind: store.project.cplMetadata(for: composition.uuid).contentKind,
                reelDurations: composition.reels.map(\.durationEditUnits),
                markerSets: markerSets))
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            if model.isLoaded {
                profileBadge

                Button {
                    model.naming.seed(from: selectedComposition?.title)
                    model.showingNamingHelper = true
                } label: {
                    // `tag`, not `textformat.abc`: every other glyph up here is a
                    // geometric outline, and abc renders as literal letters —
                    // the one item in the row that reads as text rather than
                    // as an icon. A tag is also what this does: it names the
                    // package.
                    Label("Package Name", systemImage: "tag")
                }
                .help("Build the package's DCNC name")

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

// MARK: - Outline

enum OutlineSelection: Hashable {
    case composition(UUID)
    case reel(composition: UUID, index: Int)
    case source(UUID)
    /// A reel slot's essence, identified by the pool asset (or subtitle
    /// source) it stands for. Carries the composition because a slot is only
    /// ever reached through one, and the centre pane must not jump to another
    /// CPL because you clicked a file on this one.
    case asset(composition: UUID, id: UUID)
}

extension Optional where Wrapped == OutlineSelection {
    /// True when the selection is an essence slot in the CPL tree.
    var isAsset: Bool {
        if case .asset = self { return true }
        return false
    }
}

private struct PackageOutline: View {
    @ObservedObject var model: AlphaDCPModel
    let store: DCPProjectStore
    @Binding var selection: OutlineSelection?

    var onAddComposition: () -> Void = {}
    /// (from, to) in the compositions array.
    var onMoveComposition: (Int, Int) -> Void = { _, _ in }
    var onRemoveComposition: (UUID) -> Void = { _ in }
    var onDuplicateComposition: (UUID) -> Void = { _ in }
    /// Hand this CPL's subtitle sources to AlphaSUB for correction.
    var onEditSubtitles: (UUID) -> Void = { _ in }
    /// Open the whole source package in AlphaSUB, picture and sound included.
    var onOpenPackageInAlphaSub: (() -> Void)?

    var body: some View {
        List(selection: $selection) {
            Section {
                if store.project.compositions.isEmpty {
                    Text("No CPLs").foregroundStyle(.secondary).font(.callout)
                }
                ForEach(store.project.compositions, id: \.uuid) { composition in
                    DisclosureGroup {
                        // Keyed by the reel's own id, not its position: two
                        // CPLs' reel rows otherwise shared an identity, and
                        // SwiftUI reused the first CPL's rows for every other
                        // one — which is why only the first CPL ever looked
                        // like it had picture, sound and subtitles on it.
                        ForEach(Array(composition.reels.enumerated()), id: \.element.uuid) { index, reel in
                            // Each reel lists what is actually on it: the
                            // question it answers is "what does this package
                            // contain", which the reel editor and the timeline
                            // are too busy to answer at a glance. Clicking a
                            // slot asks the follow-up — "what IS that file?" —
                            // and selects the pool asset so the Inspect tab
                            // answers it, rather than sending the operator to
                            // the Assets bin to find the same row again.
                            DisclosureGroup {
                                assetRow("Picture", reel.picture, DCPPalette.picture, "film",
                                         in: composition.uuid)
                                assetRow("Sound", reel.sound, DCPPalette.sound, "waveform",
                                         in: composition.uuid)
                                subtitleAssetRow(reel, store: store, in: composition.uuid)
                            } label: {
                                Label {
                                    HStack {
                                        Text("Reel \(index + 1)")
                                        Spacer()
                                        Text(reelTimecodeLabel(reel, rate: composition.editRate))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                } icon: {
                                    Image(systemName: "film")
                                        .foregroundStyle(DCPPalette.reel(index))
                                }
                                .tag(OutlineSelection.reel(composition: composition.uuid, index: index))
                            }
                        }
                    } label: {
                        Label {
                            HStack(spacing: 6) {
                                // Same reason as above: the fallback must be its
                                // own Text to be localizable.
                                if composition.title.isEmpty {
                                    Text("Untitled CPL")
                                } else {
                                    Text(composition.title)
                                }
                                Spacer(minLength: 0)
                                encryptionBadge(model.encryptionState(of: composition))
                            }
                        } icon: {
                            Image(systemName: "doc.text.fill")
                                .foregroundStyle(DCPPalette.subtitle)
                        }
                            .tag(OutlineSelection.composition(composition.uuid))
                    }
                    // Drop a .keys.json / .dcpdig straight onto the CPL that
                    // needs it. The menu command does the same thing, but the
                    // key file and the locked CPL are usually both already on
                    // screen — the Finder beside the navigator — and dragging
                    // one onto the other is the shorter sentence.
                    //
                    // The whole project is unlocked by the drop, not just this
                    // CPL: a package's key file covers every composition in it,
                    // and refusing keys because they were dropped on the wrong
                    // row would be pedantry.
                    .dropDestination(for: URL.self) { urls, _ in
                        guard let url = urls.first(where: Self.looksLikeKeyFile) else { return false }
                        return model.applyContentKeyFile(at: url)
                    }
                    .contextMenu {
                        let index = store.project.compositions.firstIndex { $0.uuid == composition.uuid } ?? 0
                        Button("Move Up") { onMoveComposition(index, index - 1) }
                            .disabled(index == 0)
                        Button("Move Down") { onMoveComposition(index, index + 1) }
                            .disabled(index >= store.project.compositions.count - 1)
                        Divider()
                        Button("Edit Subtitles in AlphaSUB…") {
                            onEditSubtitles(composition.uuid)
                        }
                        if let onOpenPackageInAlphaSub {
                            // Deliberately NOT called "edit". This opens the
                            // DCP folder in AlphaSUB, which reads it into an
                            // untitled AlphaSUB project — nothing saved there
                            // finds its way back. The item above it is the one
                            // that round trips, and naming this one "edit" made
                            // the two indistinguishable.
                            Button("Send to AlphaSUB (Read only)…", action: onOpenPackageInAlphaSub)
                        }
                        Divider()
                        Button("New Composition", action: onAddComposition)
                        // Duplicating is the multi-version workflow — the same
                        // picture and sound with another language's subtitles —
                        // so it belongs on the CPL itself, not only on the tab
                        // strip inside the Reels pane.
                        Button("Duplicate Composition") {
                            onDuplicateComposition(composition.uuid)
                        }
                        Button("Delete Composition", role: .destructive) {
                            onRemoveComposition(composition.uuid)
                        }
                    }
                }
            } header: {
                HStack {
                    Text("Compositions")
                    Spacer()
                    Button(action: onAddComposition) {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.borderless)
                    .help("New composition (CPL)")
                }
            }


        }
        .listStyle(.sidebar)
    }

    /// "DCP SMPTE · EN · 48 cues". The row's title is the file name, so the
    /// detail line carries what the title used to waste itself on: which
    /// format the source came from.
    /// Whether a dropped file is plausibly a content-key file.
    ///
    /// Checked before accepting, so dragging a subtitle, an MXF or a folder
    /// onto a CPL is declined and can be handled by whatever else wants it,
    /// rather than being swallowed here and reported as "no keys matched".
    static func looksLikeKeyFile(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return name.hasSuffix(".keys.json") || name.hasSuffix(".dcpdig") || name.hasSuffix(".xml")
    }

    /// The lock beside a CPL's name.
    ///
    /// Three states, and the third one is the point: an encrypted package that
    /// we hold the keys for looks different from one we do not. Before this,
    /// both looked identical to a clear package, so "why is the picture black"
    /// and "why does it say the sound is encrypted" had no answer visible
    /// anywhere in the app.
    ///
    /// Nothing at all for a clear package — a green open padlock on every
    /// unencrypted CPL would be noise on the majority case.
    @ViewBuilder
    private func encryptionBadge(_ state: DCPEncryptionState) -> some View {
        switch state {
        case .clear:
            EmptyView()
        case .locked(let missing):
            Image(systemName: "lock.fill")
                .foregroundStyle(DCPPalette.marker)
                .help(missing == 1
                      ? Text("Encrypted — 1 content key is missing. Drop its .dcpdig or .keys.json here, or use File ▸ Import Content Keys.")
                      : Text("Encrypted — \(missing) content keys are missing. Drop its .dcpdig or .keys.json here, or use File ▸ Import Content Keys."))
        case .unlocked:
            Image(systemName: "lock.open.fill")
                .foregroundStyle(DCPPalette.conformant)
                // Names the SOURCE, not just the state. "Unlocked" alone reads
                // as a property of the package; it is a property of this Mac,
                // and the difference is the whole answer to "I moved the key
                // file to the Desktop and it still opens".
                .help(model.contentKeysSource.map {
                    Text("Encrypted, and \($0.description). The package itself is still encrypted for anyone else.")
                } ?? Text("Encrypted, and unlocked — every content key for this CPL is loaded."))
        }
    }

    /// One asset line under a reel. Absent slots are shown rather than hidden:
    /// "this reel has no sound" is exactly the thing you open an outline to
    /// find out, and a missing row would read as a rendering gap.
    ///
    /// Tagged only when the slot resolves to something the Inspect tab can
    /// actually describe. An empty slot, or one referenced out of an OV with
    /// no file on this side, stays untagged and therefore unselectable —
    /// better than a row that highlights and then shows an empty inspector.
    @ViewBuilder
    private func assetRow(_ title: LocalizedStringKey,
                          _ asset: DCPAssetRef?,
                          _ colour: Color,
                          _ symbol: String,
                          in composition: UUID) -> some View {
        let row = Label {
            HStack {
                Text(title)
                Spacer()
                if let asset {
                    Text(assetSummary(asset))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text("—").foregroundStyle(.tertiary)
                }
            }
            .font(.callout)
        } icon: {
            Image(systemName: symbol)
                .foregroundStyle(asset == nil ? AnyShapeStyle(.tertiary) : AnyShapeStyle(colour))
        }
        if let id = pooledID(of: asset) {
            row.tag(OutlineSelection.asset(composition: composition, id: id))
        } else {
            row
        }
    }

    /// The pool entry a reel slot stands for. A slot records a path, the Bin
    /// records the asset, and this is the join between them.
    private func pooledID(of asset: DCPAssetRef?) -> UUID? {
        guard let path = asset?.filePath else { return nil }
        return store.project.assetPool.asset(atPath: path)?.id
    }

    /// The subtitle line distinguishes the three states the reel editor does:
    /// authored from a project source, carried through from the imported
    /// package, or empty. They export differently, so they must not look alike.
    @ViewBuilder
    private func subtitleAssetRow(_ reel: DCPReel, store: DCPProjectStore,
                                  in composition: UUID) -> some View {
        let row = Label {
            HStack {
                Text("Subtitle")
                Spacer()
                if let id = reel.subtitle?.sourceTrackID,
                   let source = store.project.subtitleSource(id) {
                    Text(source.name)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                } else if let path = reel.subtitle?.filePath {
                    Text(store.displayName(forAssetPath: path))
                        .font(.caption).foregroundStyle(DCPPalette.passthrough)
                        .lineLimit(1).truncationMode(.middle)
                } else {
                    Text("—").foregroundStyle(.tertiary)
                }
            }
            .font(.callout)
        } icon: {
            Image(systemName: "captions.bubble")
                .foregroundStyle(reel.subtitle == nil
                                 ? AnyShapeStyle(.tertiary) : AnyShapeStyle(DCPPalette.subtitle))
        }
        // Two things can be behind this row and the inspector describes both:
        // a project subtitle source, or a passthrough file in the pool. The
        // project source wins, because that is what the slot is bound to when
        // it has one — the file path is only its eventual output.
        if let trackID = reel.subtitle?.sourceTrackID,
           store.project.subtitleSource(trackID) != nil {
            row.tag(OutlineSelection.asset(composition: composition, id: trackID))
        } else if let id = pooledID(of: reel.subtitle) {
            row.tag(OutlineSelection.asset(composition: composition, id: id))
        } else {
            row
        }
    }

    /// The asset's project name — the file name until the operator renames it
    /// in the Bin — plus whatever the CPL states about it.
    private func assetSummary(_ asset: DCPAssetRef) -> String {
        // A linked sound source has no file yet: say which source, and when
        // it becomes one.
        if asset.kind == .picture, let id = asset.sourceTrackID {
            let name = store.pictureSource(id)?.name ?? String(localized: "Linked video (missing)")
            return String(localized: "\(name) · encoded at export")
        }
        if asset.kind == .sound, let id = asset.sourceTrackID {
            let name = store.soundSource(id)?.name ?? String(localized: "Sound source (missing)")
            return String(localized: "\(name) · written at export")
        }
        var parts: [String] = []
        if let path = asset.filePath { parts.append(store.displayName(forAssetPath: path)) }
        if let aspect = asset.aspectRaw { parts.append(aspect) }
        if let rate = asset.frameRateRaw { parts.append(rate) }
        if asset.keyID != nil { parts.append("encrypted") }
        return parts.joined(separator: " · ")
    }

    private func reelTimecodeLabel(_ reel: DCPReel, rate: Double) -> String {
        guard rate > 0 else { return "" }
        return Timecode.fromSeconds(Double(reel.durationEditUnits) / rate,
                                    frameRate: FrameRate.closest(to: rate)).smpteString
    }

    private func subtitleDetail(_ source: DCPSubtitleSource) -> String {
        var parts: [String] = []
        if let format = source.formatLabel { parts.append(format) }
        if !source.language.isEmpty { parts.append(source.language.uppercased()) }
        let cueCount = "\(source.cachedCueCount)"
        parts.append(String(localized: "\(cueCount) cues"))
        if let reel = source.binding.reelIndex {
            let number = "\(reel + 1)"
            parts.append(String(localized: "reel \(number)"))
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Inspector

private struct InspectorPane: View {
    @ObservedObject var model: AlphaDCPModel
    @ObservedObject var panels: DetachedPanelController
    let selection: OutlineSelection?
    @Binding var tab: InspectorTab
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
        }
        .background(Theme.panel)
        // Never leave the pane showing a tab that has gone away — switching
        // off Bv2.1 removes Markers, and tearing a tab off leaves it disabled.
        .onChange(of: availableTabs) { _, tabs in
            if !tabs.contains(tab) { tab = tabs.first ?? .metadata }
        }
        .onChange(of: panels.detached) { _, _ in
            if panels.isDetached(tab.rawValue),
               let next = availableTabs.first(where: { !panels.isDetached($0.rawValue) }) {
                tab = next
            }
        }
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
                         model.playbackEngine.seek(to: reelTimelineSeconds(ofFrame: frame, editRate: editRate))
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
            AssetInspector(store: store, model: model,
                           selectedID: model.selectedBinItemID)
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
