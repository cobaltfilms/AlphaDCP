import SwiftUI
import AppKit
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubDCPNaming
import AlphaSubFormats
import AlphaSubLanguage
import AlphaDCPKit
import AlphaSubUI

// MARK: - DCP authoring panel
//
// Lives in its own window (File ▸ Export ▸ DCP Authoring…). Flow:
// import the distribution DCP (audio loads automatically, a viewing proxy
// builds in the background) → subtitle → export a Version File referencing
// the source, or a self-contained Original Version with the media copied.

/// Runs DCP media extraction (audio WAV / viewing proxy) off the main
/// thread with progress + cancel, then hands the result to the player.
@MainActor
final class DCPMediaJobModel: ObservableObject {
    enum Phase: Equatable { case idle, audio, proxy(Double) }
    @Published var phase: Phase = .idle
    @Published var error: String?
    private var extractor: DCPMediaExtractor?

    /// Import pipeline: audio first (seconds — timeline usable right away),
    /// then the proxy in the background; the player swaps to it when ready.
    func autoPipeline(document: AlphaDCPDocument, generateProxy: Bool) {
        guard let composition = document.dcpComposition, phase == .idle else { return }
        if let proxy = DCPMediaExtractor.cachedProxyURL(for: composition) {
            document.loadVideo(from: proxy); return
        }
        let extractor = DCPMediaExtractor()
        self.extractor = extractor
        self.error = nil
        self.phase = .audio
        Task {
            do {
                if let cachedAudio = DCPMediaExtractor.cachedAudioURL(for: composition) {
                    document.loadVideo(from: cachedAudio)
                } else {
                    let wav = try await Task.detached(priority: .userInitiated) {
                        try extractor.extractAudio(composition: composition)
                    }.value
                    document.loadVideo(from: wav)
                }
                guard generateProxy, composition.reels.count == 1 else {
                    self.phase = .idle; self.extractor = nil; return
                }
                self.phase = .proxy(0)
                let proxy = try await Task.detached(priority: .utility) {
                    try extractor.generateProxy(composition: composition) { fraction in
                        Task { @MainActor [weak self] in
                            if case .proxy = self?.phase { self?.phase = .proxy(fraction) }
                        }
                    }
                }.value
                document.loadVideo(from: proxy)
            } catch let e where !(e is CancellationError) {
                if case DCPMediaExtractor.ExtractError.cancelled = e {} else {
                    self.error = e.localizedDescription
                }
            }
            self.phase = .idle
            self.extractor = nil
        }
    }

    func cancel() {
        extractor?.cancel()
    }
}

/// ISDCF naming state shared between the panel and the naming-helper sheet.
@MainActor
final class ISDCFNameModel: ObservableObject {
    @Published var title = ""
    @Published var contentType = "FTR"
    @Published var dimension = ""
    /// Free-form version/modifier token(s) appended to the content type
    /// ("SHR-1") — DaVinci's Custom Modifiers field.
    @Published var customModifiers = ""
    /// DCNC content-type `Version` — the `2` of `FTR-2`.
    ///
    /// Not stored here as truth: it is ST 429-16's `<VersionNumber>`, which the
    /// project already owns, and the panel binds both to that one value. The
    /// name said `FTR-2` while the metadata said 1 because the two were kept
    /// apart and the metadata was hardcoded.
    @Published var versionNumber: Int = 1
    /// Write version 1 into the name (`SHR-1`) rather than leaving it
    /// implied. Off by default, so names made so far do not change; set by an
    /// imported name that states it.
    @Published var showsVersionOne = false
    /// DCNC content-type `FrameRate` — stated when it is not 24. Derived from
    /// the composition's edit rate rather than typed.
    @Published var frameRate: Int?
    @Published var aspectRatio = "F-185"           // combined code from registry
    @Published var audioLanguage = "EN"
    @Published var subtitleLanguage = "XX"
    @Published var territory = "INT"
    @Published var rating = ""
    @Published var audioConfig = "51"
    @Published var resolution = "2K"
    @Published var studio = "ALS"
    @Published var facility = "ALS"
    /// The `1` of `VF-1`. Zero means "no number", which emits a bare `VF`.
    ///
    /// Several version files are commonly cut against one OV — a subtitled
    /// one, a dubbed one, a re-grade — and without a number they all arrive
    /// under the same name.
    @Published var packageVersion: Int = 0
    /// OV or VF. Here rather than in the export panel's own @State so the
    /// naming helper previews the name the export will actually write.
    @Published var packageType = "OV"

    func builder(standard: DCPStandard, packageType: String, fallbackTitle: String) -> ISDCFNameBuilder {
        var b = ISDCFNameBuilder(title: title.isEmpty ? fallbackTitle : title)
        b.contentType = contentType
        b.dimension = dimension
        b.customModifiers = customModifiers
        // Version 1 is what an absent modifier already means, so it is omitted
        // rather than written as "FTR-1" — that keeps every name this app has
        // produced so far byte-identical — unless the operator asks for it.
        b.versionNumber = (versionNumber > 1 || showsVersionOne) ? versionNumber : nil
        // DCNC states the frame rate only when it is not 24.
        b.frameRate = frameRate.flatMap { $0 == 24 ? nil : $0 }
        let parts = aspectRatio.split(separator: "-", maxSplits: 1)
        b.aspect = String(parts.first ?? "F")
        b.aspectRatio = parts.count > 1 ? String(parts[1]) : ""
        b.audioLanguage = audioLanguage
        b.subtitleLanguage = subtitleLanguage
        b.territory = territory
        b.rating = rating
        b.audioConfig = audioConfig
        b.resolution = resolution
        b.studio = studio
        b.facility = facility
        b.standard = standard
        b.packageType = packageType
        // Only stated when the operator asked for one; the builder drops it on
        // an OV, where a version number would be meaningless.
        b.packageVersion = packageVersion > 0 ? packageVersion : nil
        return b
    }

    private var seededFrom: String?

    /// Inherit every recognizable field from the imported DCP's own DCNC
    /// name (title, aspect, audio language, territory, audio config,
    /// resolution, studio, facility…). Runs once per imported package so
    /// user edits are never clobbered.
    /// Back to the defaults, for a new project. The model outlives the
    /// project it was seeded from, so a project called "VideoTest" was being
    /// offered the previous film's aspect, languages, territory, studio and
    /// facility as its package name.
    func reset() {
        title = ""; contentType = "FTR"; dimension = ""; customModifiers = ""
        versionNumber = 1; showsVersionOne = false; frameRate = nil; aspectRatio = "F-185"
        audioLanguage = "EN"; subtitleLanguage = "XX"; territory = "INT"; rating = ""
        audioConfig = "51"; resolution = "2K"; studio = "ALS"; facility = "ALS"
        packageVersion = 0; packageType = "OV"
        seededFrom = nil
    }

    func seed(from compositionTitle: String?) {
        guard let compositionTitle, compositionTitle != seededFrom else { return }
        seededFrom = compositionTitle
        let parsed = ISDCFNameParser.parse(compositionTitle)
        if let v = parsed.title { title = v }
        if let v = parsed.contentType { contentType = v }
        if let v = parsed.dimension { dimension = v }
        // The version the imported name declared. Dropped until now — the whole
        // tail after the content type was discarded — so re-exporting an
        // `FTR-2` package renamed it `FTR` and wrote metadata version 1.
        if let v = parsed.versionNumber {
            versionNumber = v
            if v == 1 { showsVersionOne = true }   // the name said "-1": keep saying it
        }
        if let v = parsed.packageVersion { packageVersion = v }
        if let v = parsed.frameRate { frameRate = v }
        if let v = parsed.aspect {
            // Keep the combined code when it matches a registry entry;
            // otherwise stash it verbatim so the name reproduces exactly.
            aspectRatio = v
        }
        if let v = parsed.audioLanguage { audioLanguage = v }
        if let v = parsed.territory { territory = v }
        if let v = parsed.rating { rating = v }
        if let v = parsed.audioConfig { audioConfig = v }
        if let v = parsed.resolution { resolution = v }
        if let v = parsed.studio { studio = v }
        if let v = parsed.facility { facility = v }
    }
}

struct DCPAuthoringPanel: View {
    @ObservedObject var document: AlphaDCPDocument
    /// Opens the KDM generator's own scene — see `AlphaDCPApp.kdmWindowID`.
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var model: DCPJobQueue
    @StateObject private var mediaJob = DCPMediaJobModel()
    /// Observed, not owned — see AlphaDCPModel.naming. The helper is also
    /// reachable from the main window, and two instances would mean the name
    /// shown there and the name exported here could differ.
    @ObservedObject var naming: ISDCFNameModel

    /// The package standard (InterOp/SMPTE). Backed by the document's
    /// compositions — the reel editor's CPLs share one standard per package —
    /// so the panel and the reel editor stay in sync both ways. Defaults to
    /// the imported DCP's own standard (avoids exporting a SMPTE copy of an
    /// InterOp source by mistake); falls back to the last manual choice when
    /// no composition exists yet.
    private var standard: DCPStandard {
        get { document.dcpComposition?.standard ?? standardFallback }
        nonmutating set {
            standardFallback = newValue
            var set = document.dcpCompositions
            for i in set.indices { set[i].standard = newValue }
            if !set.isEmpty { document.dcpCompositions = set }
        }
    }
    @State private var standardFallback: DCPStandard = .smpte
    /// OV / VF. On the shared naming model rather than in panel @State,
    /// because the naming helper shows the name this produces and the two
    /// living apart is how the helper could preview "…_OV" while the export
    /// wrote "…_VF".
    private var packageType: String {
        get { naming.packageType }
        nonmutating set { naming.packageType = newValue }
    }
    /// VF mode: emit one Version File per selected subtitle track (VF-1, VF-2…),
    /// each containing only that track — instead of one VF with every track.
    @State private var separateVFPerTrack = false
    /// OV mode: also emit a picture+sound-only "XX" CPL (no subtitles).
    @State private var includeSubtitleFreeCPL = false
    @State private var mediaMode: DCPPackageWriter.MediaMode = .copy
    /// Selected subtitle tracks — one CPL each in the exported package.
    @State private var selectedTrackIndices: Set<Int> = []
    @State private var showingNamingSheet = false
    @State private var showingEmptyTrackPopover = false
    @State private var showingSubtitleExportLayout = false
    /// Nil until the user opens the layout dialog and confirms — meaning
    /// "this export uses whatever each track already says", which is how
    /// every package written before this control existed behaved.
    @State private var subtitleExportSettings: DCPSubtitleExportSettings?
    @State private var lastResult: String?
    @State private var lastWarnings: [String] = []
    @State private var errorMessage: String?
    @AppStorage("dcpAutoProxy") private var autoProxy = true
    @State private var addSilentAudio = false
    @State private var silentChannels = 6
    @AppStorage("dcpSignPackage") private var signPackage = true
    @AppStorage("dcpEncrypt") private var encryptPackage = false
    @AppStorage("dcpValidateAfterExport") private var validateAfterExport = true
    @AppStorage("dcpDeepAnalysis") private var deepAnalysis = true
    /// The QC run, shared with the Quality Control window and the QC after
    /// an export: whichever started it, both show it.
    @ObservedObject private var qc = DCPQCSession.shared
    @State private var showingSignerSheet = false
    @State private var showingReelEditor = false

    var body: some View {
        form
            .sheet(isPresented: $showingNamingSheet) {
                ISDCFNamingSheet(naming: naming,
                                 standard: standard,
                                 fallbackTitle: document.dcpComposition?.title ?? "Untitled",
                                 allowsVersionFile: document.store.project.canBeVersionFile)
            }
            .sheet(isPresented: $showingSubtitleExportLayout) {
                DCPSubtitleExportPanel(
                    isSMPTE: standard == .smpte,
                    isBilingual: firstSelectedTrack?.isBilingual ?? false,
                    primaryLanguageDisplay: primarySubtitleLanguageDisplay,
                    trackLanguageDisplay: firstSelectedTrack?.language.rawValue,
                    initial: subtitleExportSettings ?? seededSubtitleExportSettings()
                ) { settings in
                    subtitleExportSettings = settings
                    applyStyleToSelectedTracks(settings)
                }
            }
            .sheet(isPresented: $showingSignerSheet) {
                DCPSignerSheet()
            }
            .sheet(isPresented: $showingReelEditor) {
                DCPReelEditorSheet(document: document)
            }
    }

    private var form: some View {
        Form {
            sourceSection
            compositionSection
            subtitleSection
            namingSection
            exportSection
            qcSection
            kdmSection
        }
        .formStyle(.grouped)
        .onAppear {
            naming.seed(from: document.dcpComposition?.title)
            adoptProjectVersionAndRate()
        }
        // The other direction: editing the version in the naming helper is
        // editing ST 429-16's VersionNumber, so it lands in the project the
        // metadata editor reads. Without this the helper would say 2, the
        // metadata editor 1, and the exported CPL whichever was consulted last
        // — the exact split this change exists to close.
        .onChange(of: naming.versionNumber) { _, new in
            guard new != document.store.project.cplMetadata.versionNumber else { return }
            document.store.updateCPLMetadata { $0.versionNumber = new }
            // The version number is the project's (ST 429-16 VersionNumber,
            // saved with it), so changing it here is an edit like any other.
            // It was written without a word, which went unnoticed only while
            // an imported project was always "edited" anyway.
            document.markDirty()
        }
        // The name's aspect field (F-166, S-200) decides the active area when
        // the CPL is written — see `DCPExportPlanner.resolvedPictureAreas`.
        // It used to be copied into the project from here, which only happened
        // while this window was open and only over a value this window had
        // itself written: an imported package never got it at all.
        .onChange(of: mediaMode) { if !encryptionAllowed { encryptPackage = false } }
        .onChange(of: packageType) { if !encryptionAllowed { encryptPackage = false } }
    }

    // MARK: Source DCP

    private var sourceSection: some View {
        Section(String(localized: "Source DCP")) {
            if let comp = document.dcpComposition {
                LabeledContent(String(localized: "Details")) {
                    Text("\(comp.standard.displayName) · \(comp.reels.count) reel(s) · \(Int(comp.editRate)) fps")
                }
                Button {
                    showingReelEditor = true
                } label: {
                    Label(String(localized: "Reels & Assets…"), systemImage: "film.stack")
                }
                .buttonStyle(.bordered)
                .help(String(localized: "Edit the reel structure: add reels from loose MXFs, swap or remove assets, split or merge reels."))
            } else {
                Text("Import the distribution DCP: its audio loads onto the timeline immediately and a viewing proxy builds in the background. Or skip the import and assemble the reel structure from loose MXF files.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button {
                    showingReelEditor = true
                } label: {
                    Label(String(localized: "Assemble Reels from MXFs…"), systemImage: "film.stack")
                }
                .buttonStyle(.bordered)
                .help(String(localized: "Build a composition reel-by-reel by probing loose MXF track files with asdcp-info — no source DCP folder required."))
            }
            // No "Open DCP…" and no proxy toggle here. Opening a package is
            // File ▸ Import DCP in AlphaDCP, and offering it a second time
            // inside the export dialog invites importing a different package
            // than the one you are exporting. The proxy is AlphaSub's answer
            // to not having a JPEG 2000 decoder; AlphaDCP decodes the real
            // picture, so there is nothing to build.

            switch mediaJob.phase {
            case .idle:
                EmptyView()
            case .audio:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Loading DCP audio…").font(.caption)
                    Button("Cancel") { mediaJob.cancel() }.buttonStyle(.link).font(.caption)
                }
            case .proxy(let fraction):
                HStack {
                    ProgressView(value: fraction).frame(width: 160)
                    Text("Viewing proxy \(Int(fraction * 100)) % — audio already loaded")
                        .font(.caption).monospacedDigit()
                    Button("Cancel") { mediaJob.cancel() }.buttonStyle(.link).font(.caption)
                }
            }
            if let mediaError = mediaJob.error {
                Label(mediaError, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
        }
    }

    // MARK: Composition

    private var compositionSection: some View {
        Section(String(localized: "Composition")) {
            // The standard is the PROJECT's, shown here and changed in the
            // toolbar. It used to be a second, two-valued picker — and since
            // the project now distinguishes SMPTE 429 from SMPTE Bv2.1, that
            // picker could quietly drop a Bv2.1 project to plain 422: setting
            // `standard` never touched `profile`, so the package would be
            // written without the constraint profile it claimed. One control,
            // one source of truth.
            LabeledContent(String(localized: "Standard")) {
                HStack(spacing: 6) {
                    Text(document.profileDisplayName)
                        .fontWeight(.medium)
                    Image(systemName: "lock.fill")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .help(String(localized: "Set in the toolbar — it applies to the whole package, so it is not a per-export choice."))

            if standard == .smpte {
                Text("Subtitles are wrapped in SMPTE 429-5 MXF track files. Note: Series-1 projectors cannot render SMPTE subtitles — deliver InterOp for older venues.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if document.store.project.canBeVersionFile {
                Picker(String(localized: "Package"), selection: $naming.packageType) {
                    Text("Version File (VF)").tag("VF")
                    Text("Original Version (OV)").tag("OV")
                }
                .pickerStyle(.segmented)
            } else {
                LabeledContent(String(localized: "Package"), value: String(localized: "Original Version (OV)"))
                    .onAppear { naming.packageType = "OV" }
            }
            Text(effectivePackageType == "OV"
                 ? String(localized: "Self-contained package — includes the source picture and sound.")
                 : String(localized: "Subtitles that reference (don't ship) the source DCP's picture and sound."))
                .font(.caption).foregroundStyle(.secondary)
            // Several VFs are commonly cut against one OV, and the number is
            // what tells them apart on a shelf. Offered only for a VF: an OV is
            // by definition the one original.
            if effectivePackageType == "VF", !separateVFPerTrack {
                Stepper(value: $naming.packageVersion, in: 0...9) {
                    LabeledContent(String(localized: "Package version"),
                                   value: naming.packageVersion == 0
                                     ? String(localized: "None (VF)")
                                     // Interpolated as a String, not an Int:
                                     // Swift emits %lld for an integer, which
                                     // would not match the %@ key in the
                                     // catalog and would ship English.
                                     : String(localized: "VF-\(String(naming.packageVersion))"))
                }
                .help(String(localized: "Numbers this version file — VF-1, VF-2 — so several VFs cut against one OV can be told apart. Separate from the content version (FTR-2), which says the content itself changed."))
            }
            if effectivePackageType == "VF", selectedTrackIndices.count > 1 {
                Toggle(String(localized: "Separate Version File per subtitle track"),
                       isOn: $separateVFPerTrack)
                    .help(String(localized: "On: each selected subtitle track becomes its own Version File (VF-1, VF-2 …), containing only that track. Off: one Version File holds every selected track as separate CPLs."))
                if separateVFPerTrack {
                    Text("\(selectedTrackIndices.count) Version Files will be written: VF-1 … VF-\(selectedTrackIndices.count), one per track.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if sourceHasNoSound {
                Toggle(String(localized: "Add silent audio track"), isOn: $addSilentAudio)
                    .help(String(localized: "Generates a digital-silence PCM MXF per reel — some servers require a sound asset."))
                if addSilentAudio {
                    Picker(String(localized: "Channels"), selection: $silentChannels) {
                        Text("2.0 Stereo").tag(2)
                        Text("5.1 Surround").tag(6)
                        Text("7.1 Surround").tag(8)
                    }
                    .pickerStyle(.segmented)
                }
            }
            Toggle(String(localized: "Sign CPL and PKL"), isOn: $signPackage)
                .help(String(localized: "Adds an XML digital signature with the signer certificate — required for encrypted deliveries and expected by many servers. A DCI-compliant self-signed chain is generated on first use; import a facility/registered signer via Manage Signer."))
            if signPackage {
                Button {
                    showingSignerSheet = true
                } label: {
                    Label(String(localized: "Manage Signer…"), systemImage: "signature")
                }
                .buttonStyle(.link)
            }
            // Hidden rather than disabled for the one combination that cannot
            // be encrypted (OV + Copy) — see `encryptionAllowed`.
            if standard == .smpte && encryptionAllowed {
                Toggle(String(localized: "Encrypt (AES-128)"),
                       isOn: $encryptPackage)
                    .help(effectivePackageType == "VF"
                          ? String(localized: "Encrypts the essence this Version File writes — its subtitle track files. Picture and sound come from the Original Version and keep whatever state they have there. A KDM is required to play it back; the content keys are saved beside the package and are the only way to issue one later.")
                          : String(localized: "Encrypts ALL essence — picture, sound and subtitles (the media is AES-encrypted during the rewrap pass). A KDM is required to play it back. The content keys are saved as a .dcpdig key file, where you choose below, and in this Mac's key store — keep the key file safe, it is the only way to issue KDMs on another workstation."))
                if encryptPackage {
                    Label(String(localized: "The content keys are written to a .dcpdig key file — required to issue KDMs. Keep it safe and out of the DCP."),
                          systemImage: "key.fill")
                        .font(.caption).foregroundStyle(.secondary)
                    // Where those keys land is a house policy, so it is settled
                    // here — at the moment encryption is chosen — and remembered
                    // for the next export.
                    DCPKeyFileDestinationsView()
                        .padding(.leading, 20)
                    if effectivePackageType == "VF" {
                        Label(String(localized: "Subtitles only: the picture and sound this VF references stay as they are in the Original Version."),
                              systemImage: "info.circle")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if effectivePackageType == "OV" {
                if document.dcpComposition != nil, essenceIsAllLinked {
                    // Nothing to copy or rewrap: every picture and sound comes
                    // from a linked video or WAV and is encoded at export.
                    Text("Picture and sound are encoded from the linked media when the DCP is exported, into new MXF track files.")
                        .font(.caption).foregroundStyle(.secondary)
                    pictureBitRateControl
                } else if document.dcpComposition != nil {
                    Picker(String(localized: "Media"), selection: $mediaMode) {
                        Text("Copy MXF").tag(DCPPackageWriter.MediaMode.copy)
                        Text("Rewrap MXF").tag(DCPPackageWriter.MediaMode.rewrap)
                    }
                    .pickerStyle(.segmented)
                    .disabled(mediaModeIsForced)
                    .onAppear { if mediaModeIsForced { mediaMode = .rewrap } }
                    .onChange(of: exportProfile) { p in if p.enforcesBv21 { mediaMode = .rewrap } }
                    Text(exportProfile.enforcesBv21
                         ? String(localized: "Bv2.1 requires a rewrap: the sound has to be re-laid into the 16-channel container RDD 52 §10.3.1 specifies, and copying cannot change a container.")
                         : (mediaMode == .copy
                            ? String(localized: "Copy keeps the source picture/sound MXFs byte-identical (hashes reused) — instant on the same volume.")
                            : String(localized: "Rewrap rewrites each frame into new MXF containers with fresh UUIDs (a new package identity; minutes for a feature). Required for encryption.")))
                        .font(.caption).foregroundStyle(.secondary)
                    if !(document.store.project.pictureSources ?? []).isEmpty {
                        pictureBitRateControl
                    }
                    // No subtitle-free "XX" CPL toggle. That is a VF-packaging
                    // idea from AlphaSub's single-track world; in AlphaDCP a CPL
                    // without subtitles is simply a composition you add in the
                    // Compositions pane, so the toggle was a second, hidden way
                    // to create one.
                } else {
                    Text("No source DCP imported — the OV will contain subtitles only. Import the source DCP to include its picture and sound.")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        }
    }

    /// The JPEG 2000 data rate for pictures made from linked videos. On the
    /// project rather than the panel: it is part of what the package is, and
    /// a re-export has to make the same picture.
    private var pictureBitRateControl: some View {
        let mbps = Binding<Double>(
            get: { Double(document.pictureBitRateMbps) },
            set: { document.pictureBitRateMbps = Int($0.rounded()) })
        return VStack(alignment: .leading, spacing: 4) {
            LabeledContent(String(localized: "Picture data rate")) {
                HStack(spacing: 8) {
                    Slider(value: mbps, in: 1...Double(DCPPackagingOptions.maximumPictureBitRateMbps), step: 1)
                        .frame(minWidth: 140)
                    TextField(String(localized: "Picture data rate"),
                              value: Binding(get: { document.pictureBitRateMbps },
                                             set: { document.pictureBitRateMbps = $0 }),
                              format: .number)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 48)
                    Text(verbatim: "Mb/s")
                        .foregroundStyle(.secondary)
                }
            }
            Text("Pictures made from linked videos are encoded at this rate when the DCP is exported. DCI allows up to 250 Mb/s; a lower rate makes a smaller package at some cost in detail.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: Subtitles

    private var subtitleSection: some View {
        Section(compositionDrivenSubtitles
                ? String(localized: "Compositions (CPLs)")
                : String(localized: "Subtitle Tracks (one CPL per track)")) {
            // The panel used to draw the subtitle-TRACK checkboxes here even in
            // composition-driven mode, where the export ignores them entirely
            // (see `exportsCompositions`) — so a four-language project exported
            // all four CPLs whatever the operator ticked. Tick the CPLs
            // themselves instead, all of them, so the default is what everybody
            // expects; unticking one is how you hold a language back.
            if compositionDrivenSubtitles {
                ForEach(document.dcpCompositions, id: \.uuid) { comp in
                    Toggle(isOn: Binding(
                        get: { !deselectedCompositionIDs.contains(comp.uuid) },
                        set: { on in
                            if on { deselectedCompositionIDs.remove(comp.uuid) }
                            else { deselectedCompositionIDs.insert(comp.uuid) }
                        })) {
                        Text("\(comp.title) (\(compositionSubtitleDCNC(for: comp)))")
                    }
                }
                if exportedCompositions.count < document.dcpCompositions.count {
                    Text("Unticked CPLs are left out of the package. Everything else — picture, sound, metadata — is unchanged.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Every composition in the project is exported as its own CPL. Add or remove them in the reel editor (Source DCP ▸ Reels & Assets…).")
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if isMultiReel {
                Label(String(localized: "This DCP has \(document.dcpComposition?.reels.count ?? 0) reels — assign a subtitle to each reel in the reel editor (Source DCP ▸ Reels & Assets…). The per-reel assignments drive the export."),
                      systemImage: "film.stack")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                newEmptyTrackButton
            } else {
                // Only subtitles that are IN the composition. One that is merely
                // an asset — imported into the Bin and placed on no reel —
                // used to be listed here with a checkbox, and ticking it wrote
                // a CPL for a subtitle nobody had put in the film.
                let offered = offeredTrackIndices
                let tracks = document.subtitleDocument.tracks
                ForEach(offered, id: \.self) { idx in
                    let track = tracks[idx]
                    Toggle(isOn: Binding(
                        get: { selectedTrackIndices.contains(idx) },
                        set: { on in
                            if on { selectedTrackIndices.insert(idx) }
                            else { selectedTrackIndices.remove(idx) }
                        })) {
                        Text("\(track.name) (\(track.language.rawValue), \(track.subtitles.count) cues)")
                    }
                }
                if offered.count < tracks.count {
                    // Text, so the key is %@ whatever the checker guesses from the name.
                    let unplaced = "\(tracks.count - offered.count)"
                    Label(String(localized: "\(unplaced) subtitle(s) in the Assets are not placed on a reel and are not exported. Drag one onto a reel in the timeline to include it."),
                          systemImage: "tray")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if selectedTrackIndices.isEmpty, !offered.isEmpty {
                    if document.dcpComposition != nil {
                        // An unticked switch beside an imported subtitle read
                        // as "this subtitle is left out", which is the reverse
                        // of what happens: with nothing ticked the compositions
                        // themselves are exported, subtitles included.
                        Text("Nothing is ticked, so every CPL is exported with the subtitles it has on its reels. Tick a track to write one CPL per ticked track instead.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("Select at least one track. Each selected track becomes its own composition (CPL) in the package — e.g. FR and NL versions sharing the same picture and sound.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                newEmptyTrackButton
            }

            // ONE subtitle window. There used to be two — a track-level
            // "DCP Subtitle Settings" sheet and this export layout panel —
            // which is precisely the confusion the split was meant to remove:
            // both edited the font, both wrote the same metadata, and only one
            // of them had the position controls. This panel absorbed the
            // sheet's exclusive fields (shadow effect, AspectAdjust, font URN,
            // horizontal offset), so nothing was lost in the merge.
            Button {
                subtitleExportSettings = seededSubtitleExportSettings()
                showingSubtitleExportLayout = true
            } label: {
                Label(String(localized: "DCP Subtitle Settings…"), systemImage: "textformat")
            }
            .disabled(subtitleStyleTargets.isEmpty)
            .help(String(localized: "Font, size, weight, colour, effect, position, alignment, text direction and schema — the same controls as AlphaSUB's DLP subtitle export."))

            // A disabled button with no reason beside it is the thing people
            // file bugs about. Say what is missing.
            if subtitleStyleTargets.isEmpty {
                Text("No subtitle track to style yet — assign one to a reel first.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if subtitleExportSettings != nil {
                Text("Export layout set: V \(subtitleLayoutSummary). Clear it to fall back to each track's own settings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button(String(localized: "Clear Export Layout")) {
                    subtitleExportSettings = nil
                }
                .buttonStyle(.link)
                .font(.caption)
            }

            // Live timecode validation against the imported DCP.
            ForEach(validationFindings) { finding in
                Label(finding.message,
                      systemImage: finding.severity == .error
                        ? "xmark.octagon.fill" : "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(finding.severity == .error ? .red : .orange)
            }
        }
    }

    // MARK: - DLP export layout

    /// The tracks the subtitle settings apply to — which is NOT always the
    /// ticked ones.
    ///
    /// A multi-reel DCP is authored reel by reel in the reel editor, so this
    /// panel shows no track checkboxes at all and `selectedTrackIndices` stays
    /// empty for ever. Gating the settings button on it left the button dead
    /// on exactly the packages most likely to need styling. Fall back to the
    /// tracks the reels actually reference.
    /// The profile the package will claim. One source of truth with the
    /// toolbar badge and the export dialog's read-only display.
    private var exportProfile: DCPProfile { document.profile }

    /// The MCA labelling for the sound we write, from the project's routing.
    private var exportMCAConfig: String? {
        DCPAudioRouting.exportConfig(routing: document.audioRouting,
                                     profile: exportProfile)
    }

    /// "New Empty Subtitle Track…", shared by the single-reel and the
    /// multi-reel form. It used to exist only in the single-reel one, so the
    /// packages that most need a subtitle on every reel could not make one
    /// here at all.
    @ViewBuilder
    private var newEmptyTrackButton: some View {
        Button {
            showingEmptyTrackPopover = true
        } label: {
            Label(String(localized: "New Empty Subtitle Track…"), systemImage: "plus")
        }
        .popover(isPresented: $showingEmptyTrackPopover, arrowEdge: .bottom) {
            EmptyTrackPopover(document: document) { newIndex in
                // A new track is made FOR this composition, so it goes
                // on its reel — an unplaced subtitle is an asset, and
                // assets are not exported.
                let tracks = document.subtitleDocument.tracks
                let composition = document.selectedComposition ?? document.dcpComposition
                if tracks.indices.contains(newIndex), let composition,
                   !composition.reels.isEmpty {
                    // One slot per source, so one empty source per
                    // reel that has no subtitle yet — on the CPL that
                    // is selected, not always the first. Reel 1 alone
                    // left reels 2+ of a feature without a MainSubtitle
                    // (RDD 52 §8.3.1 wants it on every reel or none).
                    let language = tracks[newIndex].language
                    var sourceID: UUID? = tracks[newIndex].id
                    for (reelIndex, reel) in composition.reels.enumerated()
                    where reel.subtitle == nil {
                        let id = sourceID ?? document.addEmptyDCPSubtitleTrack(language: language)
                        sourceID = nil
                        document.store.placeDraggedItem(id, onReel: reelIndex,
                                                        of: composition.uuid)
                        document.markDirty()
                    }
                } else {
                    selectedTrackIndices.insert(newIndex)
                }
                showingEmptyTrackPopover = false
            }
        }
    }

    /// The subtitle tracks this window may offer for export: those that are
    /// part of a composition. A subtitle that only sits in the Assets — placed
    /// on no reel, bound to no CPL — is not in the film and is not offered.
    ///
    /// A project with no composition at all has nothing to place a subtitle
    /// ON (the subtitle-only package of the old workflow), so there every
    /// track is offered, as before.
    private var offeredTrackIndices: [Int] {
        let tracks = document.subtitleDocument.tracks
        let project = document.store.project
        guard !project.compositions.isEmpty else { return Array(tracks.indices) }
        let onAReel = Set(project.compositions.flatMap(\.reels)
            .compactMap { $0.subtitle?.sourceTrackID })
        return tracks.indices.filter { index in
            let id = tracks[index].id
            if onAReel.contains(id) { return true }
            guard let source = project.subtitleSource(id) else { return false }
            // Parsed out of an imported package (it belongs to that CPL), or
            // bound to one of a composition's reels.
            return source.compositionID != nil || source.binding.compositionID != nil
        }
    }

    private var subtitleStyleTargets: [Int] {
        if !selectedTrackIndices.isEmpty { return selectedTrackIndices.sorted() }
        let tracks = document.subtitleDocument.tracks
        let assigned = Set(document.dcpCompositions
            .flatMap(\.reels)
            .compactMap { $0.subtitle?.sourceTrackID })
        return tracks.indices.filter { assigned.contains(tracks[$0].id) }
    }

    private var firstSelectedTrack: Track? {
        guard let index = subtitleStyleTargets.first else { return nil }
        let tracks = document.subtitleDocument.tracks
        return tracks.indices.contains(index) ? tracks[index] : nil
    }

    private var primarySubtitleLanguageDisplay: String {
        firstSelectedTrack?.language.rawValue ?? ""
    }

    private var subtitleLayoutSummary: String {
        guard let settings = subtitleExportSettings else { return "" }
        return String(format: "%.1f%% · %@ · %@",
                      settings.vPositionFromBottom,
                      settings.vAlign.rawValue,
                      settings.direction.rawValue)
    }

    /// Open the dialog on what the track already says, not on the defaults.
    ///
    /// An imported package's own font, size and colour must survive being
    /// looked at: seeding from the defaults would mean opening the dialog and
    /// pressing Export silently reformatted somebody else's DCP.
    private func seededSubtitleExportSettings() -> DCPSubtitleExportSettings {
        guard let track = firstSelectedTrack else { return DCPSubtitleExportSettings() }
        let displayedVPosition: Double = {
            if case .percentage(let pct) = track.defaultVerticalPosition {
                return DCPExportVPosition.displayed(fromStored: pct)
            }
            return 8
        }()
        var settings = DCPSubtitleExportSettings(style: DCPSubtitleStyle.extract(from: track),
                                                 vPositionFromBottom: displayedVPosition)
        if case .percentage(let pct) = track.defaultHorizontalPosition {
            settings.hPosition = pct
        }
        settings.frameRate = track.effectiveFrameRate(default: .fps24)
        // Seed the direction the same way the writer derives it, so the
        // dialog opens showing what an untouched export would actually emit
        // — an Arabic track must not present as "ltr" and then ship "rtl".
        settings.direction = DCPSubtitleExportSettings.Direction(
            rawValue: DCPSMPTEExporter.smpteDirection(for: track.language.rawValue,
                                                      options: ExportOptions?.none)) ?? .ltr
        return settings
    }

    /// Persist the font-level part of the dialog onto every ticked track.
    ///
    /// Font id, colour and aspect have no `ExportOptions` override — the
    /// exporters read them from the track and nowhere else — so a dialog that
    /// only filled in export options would show controls that did nothing.
    /// The layout half (position, alignment, direction, schema) is *not*
    /// written here; it rides on the request, because it belongs to this run.
    private func applyStyleToSelectedTracks(_ settings: DCPSubtitleExportSettings) {
        document.snapshotForUndo()
        var tracks = document.subtitleDocument.tracks
        for index in subtitleStyleTargets where tracks.indices.contains(index) {
            var track = tracks[index]
            settings.applying(to: DCPSubtitleStyle.extract(from: track)).apply(to: &track)
            // Horizontal position is a track default, not an export option —
            // `ExportOptions` has no hPosition, so a control that only filled
            // in export options would do nothing at all here.
            track.defaultHorizontalPosition = .percentage(settings.hPosition)
            tracks[index] = track
        }
        document.subtitleDocument = .init(tracks: tracks)
    }

    /// What the writer gets. Empty until the user confirms the dialog.
    private var subtitleLayoutForExport: DCPPackageWriter.Request.SubtitleLayout {
        guard let settings = subtitleExportSettings else { return .init() }
        var extra: [String: String] = [
            "dcp_text_direction": settings.direction.rawValue,
            "smpte_schema_version": settings.smpteSchemaVersion,
        ]
        if firstSelectedTrack?.isBilingual == true {
            extra["dcp_bilingual_lang"] = settings.bilingualLanguageTag
        }
        // `vPosition` is already "percent up from the bottom" on both sides —
        // the exporter's own comment says so — so this is a copy, not a
        // conversion. Converting here would double-flip it.
        return .init(vPosition: settings.vPositionFromBottom,
                     lineHeight: settings.lineHeight,
                     extra: extra)
    }

    /// Timecode findings for the panel-ticked tracks (normal flow).
    private var selectedTrackValidationFindings: [DCPTimecodeValidator.Finding] {
        guard let composition = document.dcpComposition else { return [] }
        let tracks = document.subtitleDocument.tracks
        return selectedTrackIndices.sorted().flatMap { idx in
            tracks.indices.contains(idx)
                ? DCPTimecodeValidator.validate(track: tracks[idx], composition: composition)
                : []
        }
    }

    /// Timecode findings for the reel-editor-authored project tracks across
    /// ALL compositions/CPLs (composition-driven flow). Panel-ticked tracks
    /// are irrelevant here — composition-driven export ignores them, so their
    /// errors must not block the export button.
    private var authoredReelValidationFindings: [DCPTimecodeValidator.Finding] {
        let tracks = document.subtitleDocument.tracks
        return exportedCompositions.flatMap { comp in
            comp.reels.compactMap { $0.subtitle?.sourceTrackID }.flatMap { id -> [DCPTimecodeValidator.Finding] in
                guard let track = tracks.first(where: { $0.id == id }) else { return [] }
                return DCPTimecodeValidator.validate(track: track, composition: comp)
            }
        }
    }

    /// The findings that actually gate export, per the active mode.
    private var validationFindings: [DCPTimecodeValidator.Finding] {
        compositionDrivenSubtitles ? authoredReelValidationFindings : selectedTrackValidationFindings
    }

    private var hasValidationErrors: Bool {
        validationFindings.contains { $0.severity == .error }
    }

    /// Why the Export button is disabled, or nil when it's enabled. Surfaced
    /// under the button so multi-reel/per-reel users aren't left guessing.
    private var exportDisabledReason: String? {
        if hasValidationErrors {
            return String(localized: "Fix the timecode errors above before exporting.")
        }
        // A package with no subtitles at all is a perfectly ordinary
        // deliverable — a picture-and-sound OV, or the "XX" version of a
        // multi-language set. Blocking the export on it made the commonest
        // conversion impossible.
        if !compositionDrivenSubtitles && selectedTrackIndices.isEmpty
            && document.dcpComposition == nil {
            return String(localized: "Nothing to export: import a DCP or add a composition first.")
        }
        // Unticking every CPL is not a package, it is an empty folder.
        if compositionDrivenSubtitles && exportedCompositions.isEmpty {
            return String(localized: "Every CPL is unticked — tick at least one to export.")
        }
        if let duplicate = duplicateCPLReason {
            return duplicate
        }
        return nil
    }

    /// True when the export writes one CPL per composition (the reel-editor
    /// tabs) — including the re-export of an imported package, where nothing
    /// is ticked but the composition itself is the deliverable.
    private var exportsCompositions: Bool {
        compositionDrivenSubtitles
            || (selectedTrackIndices.isEmpty && document.dcpComposition != nil)
    }

    /// A duplicated CPL is a working convenience, not a deliverable: two
    /// compositions exported with the same name — or the same subtitle on
    /// every reel — would produce a DCP carrying the same CPL twice. The
    /// export stays blocked until the copy is made distinct; that
    /// modification is the point of duplicating.
    private var duplicateCPLReason: String? {
        let comps = exportedCompositions
        guard exportsCompositions, comps.count > 1 else { return nil }

        // The names exactly as the export will write them.
        var seenNames: [String: Int] = [:]
        for (i, comp) in comps.enumerated() {
            let name = compositionCPLName(for: comp)
            if let first = seenNames[name] {
                return String(localized: "CPL \(first + 1) and CPL \(i + 1) would both export as “\(name)” — rename one before exporting (a DCP cannot carry two CPLs with the same name).")
            }
            seenNames[name] = i
        }

        // Content: the subtitle assignment of every reel.
        func signature(_ comp: DCPComposition) -> String {
            comp.reels.map { reel in
                reel.subtitle?.sourceTrackID?.uuidString
                    ?? reel.subtitle?.filePath
                    ?? "-"
            }.joined(separator: "|")
        }
        var seenSignatures: [String: Int] = [:]
        for (i, comp) in comps.enumerated() {
            let sig = signature(comp)
            if let first = seenSignatures[sig] {
                return String(localized: "CPL \(first + 1) and CPL \(i + 1) have identical content (the same subtitle on every reel) — modify one before exporting.")
            }
            seenSignatures[sig] = i
        }
        return nil
    }

    /// True when the imported/assembled composition has more than one reel.
    private var isMultiReel: Bool {
        (document.dcpComposition?.reels.count ?? 0) > 1
    }

    // MARK: Naming

    /// Manual per-CPL name overrides, keyed by track id (empty = generated).
    @State private var cplNameOverrides: [UUID: String] = [:]

    private var namingSection: some View {
        Section(String(localized: "Naming (ISDCF)")) {
            // One CPL per selected track — generated from the helper's
            // fields with each track's subtitle language, editable in place.
            let tracks = document.subtitleDocument.tracks
            if compositionDrivenSubtitles {
                // Show the name each CPL will actually be written under, not
                // the helper's raw field: the language segment is derived from
                // the subtitles assigned to that CPL, so a field reading
                // "IT-EN" beside a package written as "IT-XX" is exactly the
                // confusion this replaces. What is listed here is what lands
                // on disk.
                ForEach(exportedCompositions, id: \.uuid) { comp in
                    Text(compositionCPLName(for: comp))
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .lineLimit(2)
                }
                if includeSubtitleFreeCPL, effectivePackageType == "OV",
                   document.dcpComposition != nil {
                    Text(subtitleFreeCPLName())
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .lineLimit(2)
                }
                Text("The language segment follows the subtitles assigned to each CPL in the reel editor.")
                    .font(.caption2).foregroundStyle(.secondary)
            } else if selectedTrackIndices.isEmpty {
                Text(isdcfName)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .lineLimit(2)
            } else {
                ForEach(selectedTrackIndices.sorted(), id: \.self) { idx in
                    if tracks.indices.contains(idx) {
                        let track = tracks[idx]
                        HStack(spacing: 6) {
                            TextField("", text: Binding(
                                get: { cplNameOverrides[track.id] ?? cplName(for: track) },
                                set: { cplNameOverrides[track.id] = $0 }),
                                prompt: Text(cplName(for: track)))
                                .font(.caption.monospaced())
                            if cplNameOverrides[track.id] != nil {
                                Button {
                                    cplNameOverrides[track.id] = nil
                                } label: {
                                    Image(systemName: "arrow.uturn.backward.circle")
                                }
                                .buttonStyle(.plain)
                                .help(String(localized: "Reset to the generated name"))
                            }
                        }
                    }
                }
            }
            Button(String(localized: "Naming Helper…")) {
                naming.seed(from: document.dcpComposition?.title)
                // Seed the language from what the CPLs actually carry. Seeding
                // from the panel's ticked tracks gave "XX" in a
                // composition-driven project (nothing is ticked there), so the
                // helper opened claiming no subtitles for a package full of them.
                naming.subtitleLanguage = compositionDrivenSubtitles
                    ? (exportedCompositions.first.map(compositionSubtitleDCNC) ?? subtitleDCNC)
                    : subtitleDCNC
                showingNamingSheet = true
            }
        }
    }

    private func cplName(for track: Track) -> String {
        var builder = naming.builder(standard: standard,
                                     packageType: effectivePackageType,
                                     fallbackTitle: document.dcpComposition?.title ?? "Untitled")
        builder.subtitleLanguage = dcncLanguage(for: track)
        return builder.build()
    }

    /// CPL name for the subtitle-free "XX" composition.
    private func subtitleFreeCPLName() -> String {
        var builder = naming.builder(standard: standard,
                                     packageType: effectivePackageType,
                                     fallbackTitle: document.dcpComposition?.title ?? "Untitled")
        builder.subtitleLanguage = "XX"
        return builder.build()
    }

    /// The name actually used at export: manual override when non-empty.
    private func resolvedCPLName(for track: Track) -> String {
        if let override = cplNameOverrides[track.id],
           !override.trimmingCharacters(in: .whitespaces).isEmpty {
            return override.trimmingCharacters(in: .whitespaces)
        }
        return cplName(for: track)
    }

    /// Point the name's version and frame rate at the project's own values, so
    /// the ISDCF field and the ST 429-16 metadata editor cannot disagree.
    ///
    /// The version number is ONE fact with two spellings — `FTR-2` in the name
    /// and `<VersionNumber>2</VersionNumber>` in the CPL. It was previously
    /// stored in neither place and hardcoded to 1 at export, so the metadata
    /// editor's stepper sat at 1 under a label reading `…FTR-2-25…`.
    ///
    /// The project wins over the name when it states something, because it is
    /// what the metadata editor edits and what the CPL was imported with; the
    /// name only seeds it (in `seed(from:)`) when the project has nothing to
    /// say. The frame rate is not editable at all — it is the composition's
    /// edit rate or nothing.
    private func adoptProjectVersionAndRate() {
        let stored = document.store.project.cplMetadata.versionNumber
        if stored > 0 { naming.versionNumber = stored }
        if let rate = document.dcpComposition?.editRateNum {
            naming.frameRate = rate
        }
    }

    private func dcncLanguage(for track: Track) -> String {
        let raw = track.language.rawValue
        if let dcnc = ISDCFLanguageTable.dcnc(forBCP47: raw) { return dcnc }
        return raw.isEmpty ? "XX" : String(raw.prefix(2)).uppercased()
    }

    private var subtitleDCNC: String {
        let tracks = document.subtitleDocument.tracks
        guard let first = selectedTrackIndices.sorted().first,
              tracks.indices.contains(first) else { return "XX" }
        return dcncLanguage(for: tracks[first])
    }

    /// Picture stored/active dimensions from the source picture asset's
    /// ScreenAspectRatio ("2048 858") — nil for subtitle-only OVs.
    /// How many channels the composition's sound track file actually has.
    ///
    /// Probed from the MXF, because that is the only place the answer lives:
    /// the CPL's `MainSoundConfiguration` has to describe the essence, and a
    /// guess produced a package whose name said 71, whose essence had eight
    /// channels and whose metadata said 5.1.
    ///
    /// Falls back to the layout the operator recorded in the project metadata,
    /// then to nil — which omits the element rather than stating something
    /// unverified.
    private func soundChannelCount(composition: DCPComposition?) -> Int? {
        guard let sound = composition?.reels.first?.sound else { return nil }
        if let path = sound.filePath,
           let layout = SMPTEMXFWriter.probePCM(URL(fileURLWithPath: path)),
           layout.channelCount > 0 {
            return layout.channelCount
        }
        return DCPPackageWriter.CompositionMetadata
            .channelCount(soundConfig: document.store.project.cplMetadata.mainSoundConfiguration)
    }

    private var sourceHasNoSound: Bool {
        guard let comp = document.dcpComposition else { return true }
        return comp.reels.first?.sound == nil
    }

    private var effectivePackageType: String {
        guard document.dcpComposition != nil, document.store.project.canBeVersionFile else { return "OV" }
        return packageType
    }

    // MARK: Composition-driven subtitles (reel editor assignments)

    /// CPLs the operator has held back, by composition id.
    ///
    /// Stored as the EXCLUSIONS, not the selection: a composition added in the
    /// reel editor after this panel was opened is then ticked by construction,
    /// with no seeding pass to forget. Exporting everything is what the field
    /// expects, so it has to be the state that needs no maintenance.
    @State private var deselectedCompositionIDs: Set<UUID> = []

    /// The compositions this export will actually write a CPL for.
    private var exportedCompositions: [DCPComposition] {
        document.dcpCompositions.filter { !deselectedCompositionIDs.contains($0.uuid) }
    }

    /// True when the reel editor holds at least one *authored* per-reel
    /// subtitle assignment in ANY composition (CPL tab). In that case the
    /// export sources subtitles reel-by-reel from the compositions instead of
    /// splitting the panel-ticked tracks.
    private var compositionDrivenSubtitles: Bool {
        document.dcpCompositions.contains { comp in
            comp.reels.contains { $0.subtitle?.isReelEditorSubtitle == true }
        }
    }

    /// The subtitle-language DCNC code for one composition's CPL: the
    /// composition's explicit language when set in the reel editor (including
    /// "XX"), else its first authored project track's language, else "XX".
    private func compositionSubtitleDCNC(for comp: DCPComposition) -> String {
        let tracks = document.subtitleDocument.tracks
        return comp.subtitleDCNC { id in
            tracks.first(where: { $0.id == id })?.language.rawValue
        }
    }

    /// The single CPL name for one composition of a composition-driven export.
    private func compositionCPLName(for comp: DCPComposition) -> String {
        var builder = naming.builder(standard: standard,
                                     packageType: effectivePackageType,
                                     fallbackTitle: comp.title)
        builder.subtitleLanguage = compositionSubtitleDCNC(for: comp)
        return builder.build()
    }

    /// Copy is not a choice when the media has to be re-laid: Bv2.1 changes the
    /// container. (Sound from WAVs no longer forces it — Import Audio wraps
    /// WAVs into track files, so every sound on a reel can be copied.)
    private var mediaModeIsForced: Bool {
        exportProfile.enforcesBv21
    }

    /// Every reel's picture and sound comes from a linked source (a video, a
    /// WAV) rather than an existing track file: the materializer encodes them
    /// at export, so "Copy MXF" and "Rewrap MXF" have nothing to act on.
    private var essenceIsAllLinked: Bool {
        let compositions = document.dcpCompositions
        guard !compositions.isEmpty else { return false }
        return compositions.allSatisfy { composition in
            !composition.reels.isEmpty && !composition.reels.contains { reel in
                (reel.picture != nil && reel.pictureSourceID == nil)
                    || (reel.sound != nil && reel.soundSourceID == nil)
            }
        }
    }

    /// The mode the export uses. With all-linked essence there is no choice
    /// to show: the freshly encoded files are copied, or rewrapped when they
    /// have to be encrypted (or re-laid for Bv2.1).
    private var effectiveMediaMode: DCPPackageWriter.MediaMode {
        if mediaModeIsForced { return .rewrap }
        if essenceIsAllLinked { return encryptPackage ? .rewrap : .copy }
        return mediaMode
    }

    /// Builds one `ReelSubtitles` per composition reel from the reel editor's
    /// assignments. Reels with an empty subtitle slot are absent (the CPL
    /// emits their picture/sound but no MainSubtitle). A subtitle that is
    /// already an MXF file — user-referenced, or inherited from the imported
    /// DCP — is kept verbatim (passthrough): only *project-track* slots are
    /// composition-driven by definition; imported file subtitles are real
    /// content the user sees in the editor, not something to drop silently.
    ///
    /// Whether a project track is reel-local is asked of the export planner,
    /// not of the track's metadata. This used to read `dcp_reel_local` while
    /// the planner — which the window's own File ▸ Export runs — read the
    /// source's binding, so the same project produced two differently-timed
    /// packages depending on which Export was used.
    ///
    /// Which of those a slot is — and what happens to a referenced file that
    /// cannot ship as it is (an InterOp XML, or a file of the other standard)
    /// — is `DCPReelSubtitleCarriage`'s answer, shared with the planner. This
    /// handed every referenced file to the writer as an MXF, and the writer
    /// skips those in an InterOp package: an imported InterOp DCP re-exported
    /// with its subtitles gone and "QC passed" underneath.
    ///
    /// - Parameters:
    ///   - undeliverable: reels whose own subtitle cannot reach this package,
    ///     one message each — to be asked about BEFORE the export is queued.
    ///   - writtenTrackIDs: the project tracks these reels are written from,
    ///     the imported ones included, so the font lookup covers them.
    private func buildCompositionReelSubtitles(composition: DCPComposition,
                                               tracks: [Track],
                                               warnings: inout [String],
                                               undeliverable: inout [String],
                                               writtenTrackIDs: inout [UUID])
    -> [DCPPackageWriter.ReelSubtitles] {
        let reelDurations = composition.reels.map(\.durationEditUnits)
        var collected: [String] = []
        var refused: [String] = []
        var written: [UUID] = []
        defer {
            warnings.append(contentsOf: collected)
            undeliverable.append(contentsOf: refused)
            writtenTrackIDs.append(contentsOf: written)
        }
        let project = document.store.project
        let loaded = Set(tracks.map(\.id))
        let target = standard
        return composition.reels.enumerated().map { index, reel in
            guard let sub = reel.subtitle else { return .absent() }
            let decision = DCPReelSubtitleCarriage.decide(
                reel: reel, of: composition, in: project,
                standard: target, loadedTrackIDs: loaded)
            // The font an imported InterOp subtitle arrived with, so the asset
            // written from its cues keeps the package's own typeface.
            var ownFont: Data?
            let trackID: UUID?
            switch decision {
            case .absent:
                return .absent()
            case .projectTrack(let id):
                trackID = id
            case .importedTrack(let id, let path, let converted):
                trackID = id
                ownFont = DCPReelSubtitleCarriage.ownFont(forAssetAt: path)
                if converted {
                    collected.append(DCPReelSubtitleCarriage.conversionWarning(
                        compositionTitle: composition.title, reelIndex: index,
                        assetIsMXF: DCPReelSubtitleCarriage.isMXF(atPath: path)))
                }
            case .undeliverable(_, let assetIsMXF):
                refused.append(DCPReelSubtitleCarriage.undeliverableMessage(
                    compositionTitle: composition.title, reelIndex: index,
                    assetIsMXF: assetIsMXF, standard: target))
                return .absent()
            case .passthroughMXF:
                trackID = nil
            }
            switch trackID.map({ DCPAssetRef.SubtitleSource.projectTrack($0) }) ?? sub.subtitleSource {
            case .projectTrack(let id):
                if let track = tracks.first(where: { $0.id == id }) {
                    written.append(id)
                    // A reel-local source (imported from a multi-reel DCP,
                    // created for this reel, or assigned to it in the reel
                    // editor) already lives in the reel's own time base — use
                    // it directly. Composition-time sources are sliced to the
                    // reel's window and rebased.
                    switch DCPExportPlanner.subtitleTiming(
                        forSourceID: id, in: document.store.project,
                        composition: composition, reelIndex: index,
                        warnings: &collected) {
                    case .reelLocal:
                        return DCPPackageWriter.ReelSubtitles(track: track, fontData: ownFont)
                    case .sliceFromCompositionTime:
                        var sliced = ReelMapper.sliceReel(track: track,
                                                          reelDurations: reelDurations,
                                                          editRate: composition.editRate,
                                                          reelIndex: index)
                        sliced.fontData = ownFont
                        return sliced
                    }
                }
                return .absent()   // the referenced project track was deleted
            case .file(let path):
                // An imported subtitle MXF carries no CPL language tag; the
                // composition's own language (detected from its ISDCF title)
                // fills the gap so the exported CPL's MainSubtitleLanguageList
                // matches the subtitle XML (easyDCP code 16).
                let bcp47 = composition.language
                    .flatMap { ISDCFLanguageTable.bcp47(forDCNCTag: $0) }
                return .passthrough(mxf: URL(fileURLWithPath: path),
                                    assetUUID: sub.uuid,
                                    duration: reel.durationEditUnits,
                                    language: sub.language ?? bcp47)
            case .unset:
                return .absent()
            }
        }
    }

    /// Encryption covers the essence this package WRITES.
    ///
    /// Copy mode is the one combination refused: it puts the source picture and
    /// sound in the package byte for byte, and a package advertised as
    /// encrypted whose feature can be read off the drive is a lie. Rewrap
    /// encrypts everything; a Version File writes no media at all, so it
    /// encrypts its subtitles (an ordinary delivery that used to be impossible
    /// here); a subtitle-only OV has no media to leave behind either.
    /// The ST 429-16 metadata for one CPL written from this window.
    ///
    /// The project's metadata — what the Metadata tab shows — comes first, and
    /// the naming fields fill only what it leaves empty. It was the other way
    /// round, and worse: this window wrote the name's studio as Distributor,
    /// its facility code as Facility, "theatre" and 14 fL whatever the
    /// Metadata tab said, so an operator could fill that tab in and export a
    /// package that carried none of it.
    ///
    /// The active area is resolved by the planner from `cplName`, so a name
    /// changed in the naming helper moves it without anything being copied
    /// into the project first.
    private func panelMetadata(for composition: DCPComposition?, cplName: String,
                               soundChannels: Int?) -> DCPPackageWriter.CompositionMetadata {
        let project = document.store.project
        let own = project.cplMetadata(for: composition?.uuid)
        var metadata = DCPExportPlanner.compositionMetadata(
            from: project, composition: composition, packageName: cplName,
            fallbackAspectField: naming.aspectRatio.isEmpty ? nil : naming.aspectRatio)
        if own.contentTitleText == nil {
            metadata.fullContentTitle = naming.title.isEmpty
                ? (composition?.title ?? "Untitled") : naming.title
        }
        if metadata.releaseTerritory == nil {
            metadata.releaseTerritory = DCPPackageWriter.CompositionMetadata
                .releaseTerritory(isdcf: naming.territory)
        }
        // The same number the name's `FTR-<n>` states; the two are kept in
        // step by the form, and the name is what a booth reads.
        if !project.hasOwnMetadataSlot(composition?.uuid) {
            metadata.versionNumber = naming.versionNumber
        }
        if metadata.chain == nil { metadata.chain = "theatre" }
        if metadata.distributor == nil, !naming.studio.isEmpty { metadata.distributor = naming.studio }
        if metadata.facility == nil, !naming.facility.isEmpty { metadata.facility = naming.facility }
        // The sound track file's own channel count, unless a routing states
        // the layout — the routing is the project's invariant (RDD 52 §10.3.1).
        if project.audioRouting == nil,
           let measured = soundChannels.flatMap({
               DCPPackageWriter.CompositionMetadata.soundConfig(channels: $0)
           }) {
            metadata.mainSoundConfig = measured
        }
        return metadata
    }

    private var encryptionAllowed: Bool {
        if effectivePackageType == "VF" { return true }
        return document.dcpComposition == nil || essenceIsAllLinked || mediaMode == .rewrap
    }

    private var isdcfName: String {
        naming.builder(standard: standard,
                       packageType: effectivePackageType,
                       fallbackTitle: document.dcpComposition?.title ?? "Untitled").build()
    }

    /// The package name with an explicit version file number, for the
    /// one-VF-per-track export.
    ///
    /// The number belongs INSIDE the DCNC name's package-type field — `…_VF-2`
    /// — not bolted onto the end of a finished name. That is what this used to
    /// do: `"\(isdcfName) VF-\(n + 1)"` produced `…_SMPTE_VF VF-1`, with a
    /// space in a name that may not contain one and the field stated twice.
    private func isdcfName(packageVersion: Int) -> String {
        var builder = naming.builder(standard: standard,
                                     packageType: effectivePackageType,
                                     fallbackTitle: document.dcpComposition?.title ?? "Untitled")
        builder.packageVersion = packageVersion
        return builder.build()
    }

    // MARK: Export

    private var exportSection: some View {
        Section {
            Button {
                exportDCP()
            } label: {
                Label(String(localized: "Export DCP…"), systemImage: "square.and.arrow.up")
            }
            .disabled(exportDisabledReason != nil)
            .keyboardShortcut(.defaultAction)
            if compositionDrivenSubtitles {
                Label(String(localized: "Subtitles are assigned per reel in the reel editor — one composition (CPL) per CPL tab is exported using those assignments (the track list above is ignored)."),
                      systemImage: "film.stack")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("Authoring runs in the render queue (right) — progress and completion appear there.")
                .font(.caption).foregroundStyle(.secondary)
            if let reason = exportDisabledReason {
                Label(reason, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if let lastResult {
                Label(lastResult, systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green).font(.caption)
            }
            ForEach(lastWarnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "xmark.octagon.fill")
                    .font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
        }
    }

    // MARK: QC (ClairMeta)

    private var qcSection: some View {
        Section(String(localized: "Quality Control")) {
            Toggle(String(localized: "Validate with ClairMeta after export"),
                   isOn: $validateAfterExport)
                .help(String(localized: "Runs the open-source ClairMeta DCP validator on the package as soon as it's written, catching schema, signature, hash and naming issues before delivery."))
            Toggle(String(localized: "Deep subtitle-content inspection"),
                   isOn: $deepAnalysis)
                .help(String(localized: "When on, the bundled asdcp-unwrap and asdcp-info tools are put on the ClairMeta PATH so it can unwrap and probe the subtitle MXFs (the full ~288-check suite). When off, only the fast schema/signature/naming checks run — useful for a quick sanity check."))
            HStack {
                if let imported = document.importedPackageURL {
                    Button {
                        qc.start(packageURL: imported, deep: deepAnalysis,
                                 sessionKeys: document.sourceContentKeysByID)
                    } label: {
                        Label(String(localized: "Validate \u{201C}\(imported.lastPathComponent)\u{201D}"),
                              systemImage: "checkmark.seal")
                    }
                    .disabled(qc.isRunning || !DCPValidator.isAvailable)
                }
                Button {
                    qc.chooseAndStart(deep: deepAnalysis, sessionKeys: document.sourceContentKeysByID)
                } label: {
                    Label(document.importedPackageURL == nil
                          ? String(localized: "Validate a DCP…") : String(localized: "Another DCP…"),
                          systemImage: document.importedPackageURL == nil ? "checkmark.seal" : "folder")
                }
                .disabled(qc.isRunning || !DCPValidator.isAvailable)
                Spacer()
                Button(String(localized: "Open the QC Window")) {
                    openWindow(id: AlphaDCPApp.qcWindowID)
                }
                .buttonStyle(.link)
            }
            if !DCPValidator.isAvailable {
                Label(String(localized: "ClairMeta not found — install with: pip3 install clairmeta"),
                      systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary)
            }
            switch qc.phase {
            case .running:
                QCProgressView(session: qc, compact: true)
                HStack {
                    Spacer()
                    Button(String(localized: "Cancel QC"), role: .cancel) { qc.cancel() }
                        .controlSize(.small)
                }
            case .finished:
                QCResultView(session: qc, compact: true)
            case .cancelled:
                Label(String(localized: "The QC was cancelled. No report was written."), systemImage: "stop.circle")
                    .font(.caption).foregroundStyle(.secondary)
            case .idle:
                EmptyView()
            }
        }
    }

    // MARK: QC actions

    /// Where an auto-saved QC report goes: beside the package folder, named
    /// after it. Same folder the operator would have picked in the save panel,
    /// and the same name the panel proposed.
    static func qcReportURL(besidePackageAt packageURL: URL) -> URL {
        DCPQCSession.reportURL(besidePackageAt: packageURL)
    }

    /// The QC after an export, on the package just written: its keys were
    /// written beside it, so nothing is asked. Its verdict goes on the queue
    /// row too — the section is below the fold of a long form, and on its own
    /// it made a validation that ran look like one that never did.
    private func runQC(on packageURL: URL) {
        guard !qc.isRunning else {
            lastWarnings.append(String(localized: "A QC is already running, so the new package was not checked. Check it from the Quality Control window when that one ends."))
            return
        }
        model.setQC(.running, forPackageAt: packageURL)
        qc.start(packageURL: packageURL, deep: deepAnalysis, sessionKeys: document.sourceContentKeysByID,
                 askForKeys: false) { report, saved in
            model.setQC(report.toolError.map { .toolFailed($0) }
                        ?? .done(valid: report.valid, summary: report.summary),
                        forPackageAt: packageURL)
            if saved == nil, report.toolError == nil {
                lastWarnings.append(String(localized: "The QC report could not be saved beside the package — use “Save Report…” in the Quality Control section to save it yourself."))
            }
        }
    }

    // MARK: KDM

    private var kdmSection: some View {
        Section(String(localized: "Key Delivery (KDM)")) {
            Text("Issue KDMs to unlock an encrypted DCP on a cinema's projectors, valid for a chosen date window. Uses the key file saved when the DCP was encrypted — works from any workstation. Opens in its own window: a cinema sends a folder of certificates, one per screen, and issuing for all of them is a batch.")
                .font(.caption).foregroundStyle(.secondary)
            Button {
                openWindow(id: AlphaDCPApp.kdmWindowID)
            } label: {
                Label(String(localized: "Issue KDM…"),
                      systemImage: "key.horizontal")
            }
        }
    }

    // MARK: Actions

    private func openDCP() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = String(localized: "Choose the DCP folder (containing ASSETMAP)")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // openDCPInMainApp imports subtitles + composition, loads audio, and
        // builds the real-time Grok picture player (multi-reel native). This
        // replaces the old importDCPPackage + autoPipeline path which never
        // built the Grok player, leaving multi-reel DCPs with no picture and
        // the Export Video menu disabled.
        do {
            let result = try document.importDCPPackage(from: url)
            packageType = "VF"
            errorMessage = nil
            lastResult = String(localized: "Imported \(result.composition.title) (\(result.composition.reels.count) reels).")
            naming.seed(from: result.composition.title)
            // Build the full playback environment (audio + Grok picture).
            // This sets videoURL (via loadVideo from the extracted WAV) and
            // dcpPicture (the real-time Grok player), enabling both the
            // player and the Export Video menu item. We pass the already-
            // resolved content keys so encrypted packages don't re-prompt.
            document.startDCPPlayback(composition: result.composition,
                                       contentKeys: result.contentKeys)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func exportDCP() {
        let tracks = document.subtitleDocument.tracks
        let composition = document.dcpComposition
        // Ticked AND still offered: a track taken off its reel since it was
        // ticked is an asset again, and assets are not exported.
        let offered = Set(offeredTrackIndices)
        let selected = selectedTrackIndices.sorted().filter {
            tracks.indices.contains($0) && offered.contains($0)
        }
        // Re-export of an imported package (the correct-and-redeliver flow):
        // nothing is ticked and no reel subtitle was authored, but the
        // composition itself IS the deliverable — imported subtitle MXFs ride
        // as passthrough, markers and metadata come along. Without this the
        // button was enabled (a composition exists) yet the export silently
        // returned, because the guard below demanded a ticked track.
        let compositionDriven = compositionDrivenSubtitles
            || (selected.isEmpty && composition != nil)
        guard compositionDriven || !selected.isEmpty else { return }

        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Export Here")
        panel.message = String(localized: "Choose where to create the DCP package folder")
        guard panel.runModal() == .OK, let chosen = panel.url else { return }
        // The panel reopens where the last import was — inside that package.
        var directory = chosen
        if let package = DCPExportDestination.enclosingPackage(of: chosen) {
            guard let beside = ExportDestinationAlert.redirectOutOfPackage(package) else { return }
            directory = beside
        }

            let frameRate: FrameRate = compositionDriven
                ? FrameRate.closest(to: composition?.editRate ?? 24)
                : tracks[selected[0]].effectiveFrameRate(default: .fps24)

            // One CPL/version per selected subtitle track, named for its language.
            func makeVersion(for track: Track) -> DCPPackageWriter.SubtitleVersion {
                let reels: [DCPPackageWriter.ReelSubtitles]
                if let composition {
                    reels = ReelMapper.splitIntoReels(
                        track: track,
                        reelDurations: composition.reels.map(\.durationEditUnits),
                        editRate: composition.editRate)
                } else {
                    reels = [DCPPackageWriter.ReelSubtitles(track: track)]
                }
                return DCPPackageWriter.SubtitleVersion(
                    cplName: resolvedCPLName(for: track), reels: reels)
            }
            let trackVersions = compositionDriven ? [] : selected.map { makeVersion(for: tracks[$0]) }
            // OV only: an extra picture+sound-only "XX" CPL with no subtitles.
            // Also available in composition-driven (per-reel) mode — the reel
            // editor drives the subtitled CPL, the XX CPL rides alongside.
            let subtitleFreeVersion: DCPPackageWriter.SubtitleVersion? =
                (includeSubtitleFreeCPL && effectivePackageType == "OV" && composition != nil)
                ? DCPPackageWriter.SubtitleVersion(cplName: subtitleFreeCPLName(),
                                                   reels: [], isSubtitleFree: true)
                : nil

            // The name's content type and the CPL's ContentKind are one fact
            // in two spellings, so the name decides when it says something
            // ST 429-7 has a word for. When it does not, the project's own
            // kind stands — this used to fall back to "test", so a project
            // whose metadata said "feature" under a name with an unlisted
            // type shipped as a test. Teaser, PSA and policy also have their
            // own kinds; they were written as trailer and advertisement.
            let projectMetadata = document.store.project.cplMetadata
            let kind = DCPExportPlanner.contentKind(forDCNCType: naming.contentType)
                ?? projectMetadata.contentKind
            // SMPTE 429-16 CPL metadata, derived from the source DCP and the
            // ISDCF naming fields.
            var metadata: DCPPackageWriter.CompositionMetadata? = nil
            if standard == .smpte {
                // Resolved by the planner's rule, not this panel's own: the
                // two used to disagree, and this one ignored the metadata the
                // operator had edited (or a package had declared) in favour of
                // the asset's aspect ratio alone.
                // Ask the sound file how many channels it has. This used to
                // assume SIX whenever a reel had sound at all, so an 8-channel
                // 7.1 mix shipped a CPL declaring 51/L,R,C,LFE,Ls,Rs — the
                // package name said 71, the essence had eight channels, and
                // the metadata said 5.1. A CPL states what the track file
                // contains; it does not get to guess.
                let channels = addSilentAudio ? silentChannels
                    : soundChannelCount(composition: composition)
                metadata = panelMetadata(for: composition, cplName: isdcfName,
                                         soundChannels: channels)
            }
            // Package specs: (folder name, versions). VF-per-track produces one
            // package per subtitle track (VF-1, VF-2 …); otherwise a single
            // package holds every version (all tracks + optional XX CPL).
            let perTrackVF = !compositionDriven && effectivePackageType == "VF"
                && separateVFPerTrack && selected.count > 1
            var specs: [(name: String, versions: [DCPPackageWriter.SubtitleVersion])] = []
            /// Non-blocking warnings computed before the export (e.g. the same
            /// track feeding two CPLs); appended to the export's warning list.
            var preExportWarnings: [String] = []
            /// Reels whose own subtitle cannot reach this package — asked
            /// about below, before anything is queued.
            var undeliverableSubtitles: [String] = []
            /// The tracks the composition-driven reels are written from.
            var writtenTrackIDs: [UUID] = []
            // A VF is only valid against the exact OV it references: the CPL
            // names the OV's asset ids. If the OV is corrected or re-authored
            // (the reason many VFs come back here), those ids may no longer
            // exist — say so before the package goes out, not after a lab
            // rejects it.
            if effectivePackageType == "VF", composition != nil {
                preExportWarnings.append(String(localized: "This VF references the assets of the OV it was built from. If the OV is corrected or re-authored, regenerate this VF from the NEW OV — a VF referencing assets its OV no longer ships will not ingest."))
            }
            if compositionDriven {
                // One CPL per composition (reel-editor CPL tab), sourced
                // reel-by-reel from each composition — all in one package.
                var versions: [DCPPackageWriter.SubtitleVersion] = []
                for comp in exportedCompositions {
                    let reelSubs = buildCompositionReelSubtitles(composition: comp, tracks: tracks,
                                                                warnings: &preExportWarnings,
                                                                undeliverable: &undeliverableSubtitles,
                                                                writtenTrackIDs: &writtenTrackIDs)
                    var version = DCPPackageWriter.SubtitleVersion(
                        cplName: compositionCPLName(for: comp), reels: reelSubs)
                    // Each CPL states its own kind, version label, ratings and
                    // ST 429-16 metadata — and its active area follows ITS
                    // name, not the package's.
                    let own = document.store.project.cplMetadata(for: comp.uuid)
                    version.ratings = DCPExportPlanner.ratings(from: own)
                    // Kind and version label only for a composition with
                    // metadata of ITS OWN. One that never got any follows the
                    // package's — the name's content type included — exactly
                    // as before; overriding it from the first CPL's metadata
                    // made CPL 1 a trailer (the name) and CPL 2 a feature.
                    if document.store.project.compositionMetadata?[comp.uuid] != nil {
                        version.contentKind = own.contentKind
                        // Empty means this CPL's own name, not the first's label.
                        version.contentVersionLabel = own.contentVersionLabel ?? version.cplName
                    }
                    if standard == .smpte {
                        let channels = addSilentAudio ? silentChannels
                            : soundChannelCount(composition: comp)
                        version.metadata = panelMetadata(for: comp, cplName: version.cplName,
                                                         soundChannels: channels)
                    }
                    versions.append(version)
                }
                // The optional picture+sound-only "XX" CPL rides alongside.
                if let free = subtitleFreeVersion { versions.append(free) }
                let base = versions.count == 1 ? versions[0].cplName : isdcfName
                specs.append((base, versions))
                // Safety net: the same project track feeding two CPLs is
                // almost always a mix-up — both CPLs would carry identical
                // subtitles. Non-blocking warning, surfaced after the export.
                var used: [UUID: Int] = [:]
                var warnedPairs = Set<String>()
                for (i, comp) in exportedCompositions.enumerated() {
                    for reel in comp.reels {
                        guard let id = reel.subtitle?.sourceTrackID else { continue }
                        if let first = used[id], first != i {
                            let key = "\(min(first, i))-\(max(first, i))"
                            if warnedPairs.insert(key).inserted {
                                preExportWarnings.append(String(localized: "The same subtitle track is used in CPL \(first + 1) and CPL \(i + 1) — both CPLs will carry identical subtitles."))
                            }
                        } else {
                            used[id] = i
                        }
                    }
                }
            } else if perTrackVF {
                for (n, version) in trackVersions.enumerated() {
                    specs.append((isdcfName(packageVersion: n + 1), [version]))
                }
            } else {
                var versions = trackVersions
                if let free = subtitleFreeVersion { versions.append(free) }
                let base = (versions.count == 1) ? versions[0].cplName : isdcfName
                specs.append((base, versions))
            }
            // Fonts: the authored project tracks (composition-driven, unioned
            // across all CPLs) or the panel-ticked tracks (track-based).
            let fontTracks: [Track]
            if compositionDriven {
                // The tracks actually written — an imported subtitle written
                // from its parsed track has no `sourceTrackID` on its reel.
                var seen = Set<UUID>()
                fontTracks = writtenTrackIDs.compactMap { id -> Track? in
                    guard seen.insert(id).inserted else { return nil }
                    return tracks.first { $0.id == id }
                }
            } else {
                fontTracks = selected.map { tracks[$0] }
            }
            let fontData = document.loadFontData(preferredName: nil, tracks: fontTracks)
            // Encryption is only honoured when the media can be encrypted too
            // (OV + rewrap, or subtitle-only OV) — the UI gates this as well.
            let encrypting = encryptPackage && standard == .smpte && encryptionAllowed
            let signer = (signPackage || encrypting) ? try? DCPSigner.shared() : nil
            let subtitleLayout = subtitleLayoutForExport
            var markerWarnings: [String] = []
            let markers = composition.map {
                document.markersForExport(composition: $0, warnings: &markerWarnings)
            } ?? [:]
            preExportWarnings.append(contentsOf: markerWarnings)
            var requests = specs.map { spec -> DCPPackageWriter.Request in
                var request = DCPPackageWriter.Request(
                    packageName: spec.name,
                    contentKind: kind,
                    standard: standard,
                    sourceComposition: composition,
                    mediaMode: effectivePackageType == "OV" ? effectiveMediaMode : .reference,
                    versions: spec.versions,
                    fontData: fontData,
                    frameRate: frameRate,
                    silentAudioChannels: (addSilentAudio && sourceHasNoSound) ? silentChannels : nil,
                    metadata: metadata,
                    signer: signer,
                    encrypt: encrypting)
                request.subtitleLayout = subtitleLayout
                request.markers = markers
                request.contentVersionLabel = document.store.project.cplMetadata.contentVersionLabel
                request.ratings = DCPExportPlanner.ratings(from: document.store.project.cplMetadata)
                request.keyDestinations = DCPKeyFileSettings.shared.destinations
                // Rewrapping an ALREADY encrypted source has to decrypt it on
                // the way in. Without these the reader hands back ciphertext
                // and the write dies on "ReadFrame: The given buffer is too
                // small" — which named the buffer and not the missing key.
                request.sourceContentKeys = document.sourceContentKeysHex
                // Without this a package that satisfies every Bv2.1 rule still
                // does not CLAIM Bv2.1, and easyDCP fails it for the missing
                // Application Profile extension.
                request.profile = exportProfile
                request.mcaConfig = exportMCAConfig
                // Configuration 4 belongs to RDD 52's labelling; a labelled
                // plain ST 429-2 file declares Configuration 6. The planner
                // does the same — this path builds its own Request and would
                // otherwise disagree with it (that is how the CPL/MXF pairs
                // have drifted apart before).
                request.soundChannelConfig = DCPAudioRouting.channelAssignmentConfig(
                    routing: document.audioRouting,
                    profile: exportProfile,
                    labelled: exportMCAConfig != nil,
                    assignment: .standardDefault(for: exportProfile,
                                                 labelled: exportMCAConfig != nil))
                request.soundChannelContainer =
                    exportProfile.enforcesBv21 ? DCPAudioRouting.totalChannels : nil
                // No routed essence: the routing's sources never reach the
                // export on their own (see DCPExportPlanner) — the sound on
                // the reels is what ships.
                return request
            }
            // A cue running past the end of its reel is an error at QC, and
            // this path never went through the planner — so it asks the same
            // question of its own requests, before anything is queued. Found
            // afterwards it costs a finished package and a re-export.
            // Essence that does not run at the rate its CPL states cannot be
            // made valid by anything chosen later, so it is refused rather than
            // confirmed. Asked here as well as in the planner because this path
            // builds its own requests and has diverged from it before.
            // `sourceComposition` is the IMPORTED DCP, and it is nil for a
            // package this project authored — which is most of them. Asking it
            // meant the rule never ran on the compositions actually being
            // written, so a mismatched package exported from this window with
            // no warning at all. The set to check is the one being exported.
            let checked = exportedCompositions.isEmpty
                ? [composition].compactMap { $0 }
                : exportedCompositions
            preExportWarnings.append(contentsOf: checked.compactMap(DCPExportPlanner.unsupportedEditRate(in:)))
            let rateProblems = checked.flatMap(DCPExportPlanner.frameRateMismatches(in:))
            guard rateProblems.isEmpty else {
                ExportBlockerAlert.refuse(rateProblems)
                return
            }
            let overruns = requests.flatMap {
                DCPPackageWriter.subtitleOverruns(in: $0).map(\.message)
            }
            guard ExportBlockerAlert.confirm(overruns) else { return }
            // A subtitle that cannot reach the package is never a line in the
            // warnings after a "QC passed": the operator decides now, and if
            // they go ahead the reason stays on screen beside the result.
            guard ExportBlockerAlert.confirmLeavingSubtitlesOut(undeliverableSubtitles) else { return }
            preExportWarnings.append(contentsOf: undeliverableSubtitles)

            // Never into a folder that is already there. The writer would
            // write into it without a word, and a cancelled job cannot clean
            // up a folder it did not make (DCPJobQueue.Cancellation) — which
            // left a partial MXF inside somebody's package. Asked here, before
            // the job exists; the names of exports still in the queue count as
            // taken too, because their folders are not on disk yet.
            let destination = DCPExportDestination.resolve(
                names: requests.map(\.packageName), in: directory,
                reserved: model.reservedFolderNames(in: directory))
            guard ExportDestinationAlert.confirm(destination.renames, in: directory) else { return }
            for index in requests.indices {
                requests[index].packageName = destination.names[index]
            }

            let versionCount = specs.first?.versions.count ?? 1
            // Queue the authoring on the shared render queue (same serial
            // runner as video exports) so it's managed + non-blocking.
            let title = requests.count > 1
                ? String(localized: "DCP · \(requests.count) Version Files")
                : String(localized: "DCP · \(requests[0].packageName)")
            let versionText = "\(versionCount)"
            var detailParts = [String(localized: "\(standard.displayName) · \(versionText) composition(s)")]
            if encrypting { detailParts.append(String(localized: "encrypted")) }
            if effectivePackageType == "OV" {
                detailParts.append(essenceIsAllLinked
                    ? String(localized: "encode")
                    : (effectiveMediaMode == .rewrap ? String(localized: "rewrap") : String(localized: "copy")))
            }
            let detail = detailParts.joined(separator: " · ")
            let firstOut = directory.appendingPathComponent(requests[0].packageName)
            // The toggle is the gate — nothing else. `validate()` re-resolves
            // the python itself and reports "not installed" as a visible
            // toolError, so a missing ClairMeta produces a report saying so,
            // not an export that silently skips the QC the user asked for.
            let shouldQC = validateAfterExport

            // Warnings surface from the background closure via a small box.
            final class WarnBox: @unchecked Sendable { var warnings: [String] = [] }
            let box = WarnBox()
            box.warnings.append(contentsOf: preExportWarnings)
            // Sources become track files right before the writer runs, each for
            // exactly the span its reel names (DCPSourceMaterializer). The
            // project is snapshotted now: it may change while the job waits.
            let projectSnapshot = document.store.project
            if let composition, DCPSourceMaterializer.needsMaterializing(composition) {
                box.warnings.append(contentsOf: DCPSourceMaterializer.warnings(for: composition,
                                                                               in: projectSnapshot))
            }

            let rewrapping = effectiveMediaMode == .rewrap
            // The closure runs off the main actor, later: it gets the names as
            // they were settled above.
            let settledRequests = requests
            model.enqueueDCP(
                title: title, detail: detail, outputURL: firstOut,
                outputURLs: requests.map { directory.appendingPathComponent($0.packageName) },
                cancellableWrite: { report, cancellation in
                    // Scratch lives beside the package, on the drive the
                    // operator chose: a feature's J2K frames and MXFs are
                    // hundreds of GB, and the system temp folder put them all
                    // on the internal disk whatever the destination
                    // (2026-10-04). On the same volume the package's copy is
                    // also a clone rather than a second write.
                    // Recorded while it exists, so a killed export's scratch
                    // is swept at the next launch (ExportScratch).
                    let scratch = ExportScratch.make(in: directory)
                    defer { ExportScratch.release(scratch) }
                    if let composition, DCPSourceMaterializer.needsMaterializing(composition),
                       let available = DCPSourceMaterializer.availableBytes(at: directory) {
                        let needed = DCPSourceMaterializer.estimatedBytes(
                            for: composition, in: projectSnapshot, rewrap: rewrapping,
                            destinationClones: DCPSourceMaterializer.volumeClones(at: directory))
                        if needed > available {
                            let volume = (try? directory.resourceValues(forKeys: [.volumeNameKey]))?.volumeName
                                ?? directory.lastPathComponent
                            throw DCPSourceMaterializer.MaterializeError.notEnoughSpace(
                                volume: volume, needed: needed, available: available)
                        }
                    }
                    var urls: [URL] = []
                    for (i, original) in settledRequests.enumerated() {
                        let batch = settledRequests.count == 1 ? "" : " (VF-\(i + 1)/\(settledRequests.count))"
                        var request = original
                        try cancellation.check()
                        request.isCancelled = { cancellation.isCancelled }
                        // A cancelled export leaves nothing behind — but only a
                        // folder THIS export made. One that was already there is
                        // somebody's package and is never removed on their behalf.
                        // The queue does the removing (it alone knows a Cancel
                        // that arrived after the write returned); the claim
                        // creates the folder, so "made by this export" is
                        // something the filesystem decided. A folder that is
                        // there and empty — the one existing folder the
                        // destination check lets through — is taken over
                        // instead: a cancel empties it again and leaves it.
                        cancellation.claimFolder(
                            at: directory.appendingPathComponent(request.packageName))
                        try DCPSourceMaterializer.materialize(request: &request, project: projectSnapshot,
                                                              scratch: scratch,
                                                              isCancelled: { cancellation.isCancelled }) { label, frac in
                            report(label + batch, frac)
                        }
                        let result = try DCPPackageWriter.write(request, into: directory) { label, frac in
                            report(label + batch, frac)
                        }
                        urls.append(result.packageURL)
                        box.warnings.append(contentsOf: result.warnings)
                    }
                    return urls
                },
                onFinish: { urls in
                    lastWarnings = box.warnings
                    errorMessage = nil
                    lastResult = urls.count > 1
                        ? String(localized: "\(urls.count) Version Files written.")
                        : String(localized: "DCP written: \(urls[0].lastPathComponent)")
                    NSWorkspace.shared.activateFileViewerSelecting(urls)
                    if shouldQC, let first = urls.first { runQC(on: first) }
                })
            lastResult = String(localized: "Queued — see the render queue on the right.")
            errorMessage = nil
    }
}

// MARK: - Signer management sheet

private struct DCPSignerSheet: View {
    @Environment(\.dismiss) private var dismiss

    @State private var identity: DCPSigner.Identity?
    @State private var orgName: String = DCPSigner.organization
    @State private var working = false
    @State private var status: String?
    @State private var errorMessage: String?
    /// Moved on whenever this sheet replaced the signer, so the transfer
    /// section lists the signer just set aside among those it can restore.
    @State private var signerChanges = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Manage DCP Signer").font(.title3).bold()

            Form {
                Section(String(localized: "Current signer")) {
                    if let id = identity {
                        LabeledContent(String(localized: "Certificate")) {
                            Text(id.commonName).lineLimit(1).truncationMode(.middle)
                        }
                        LabeledContent(String(localized: "Type")) {
                            Text(id.isImported
                                 ? String(localized: "Imported (external / registered)")
                                 : String(localized: "Self-signed (DCI-compliant)"))
                        }
                        if let exp = id.notAfter {
                            LabeledContent(String(localized: "Expires")) {
                                Text(exp.formatted(date: .abbreviated, time: .omitted))
                            }
                        }
                    } else {
                        Text("No signer installed yet — one is created on first signed export.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                Section(String(localized: "Self-signed signer")) {
                    TextField(String(localized: "Organization"), text: $orgName)
                        .help(String(localized: "The organization name baked into the signer certificate's subject (e.g. your facility). Regenerate to apply."))
                    Button {
                        regenerate()
                    } label: {
                        Label(String(localized: "Regenerate Self-Signed Signer"), systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(working || orgName.trimmingCharacters(in: .whitespaces).isEmpty)
                    Text("Creates a fresh DCI-compliant chain, with new keys, under this organization name. DCPs already signed are unaffected, but KDMs and DKDMs addressed to the current certificate will no longer open until it is restored with “Restore a Replaced Signer”.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section(String(localized: "Registered / facility signer")) {
                    Button {
                        importSigner()
                    } label: {
                        Label(String(localized: "Import Signing Certificate…"), systemImage: "square.and.arrow.down")
                    }
                    .disabled(working)
                    Text("Import a signer provided by a distributor or lab: the leaf private key (unencrypted PEM) plus its certificate chain. Select the files or the folder containing them.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section(String(localized: "Export certificate (for external KDMs)")) {
                    Button {
                        exportCertificate()
                    } label: {
                        Label(String(localized: "Export Signing Certificate…"), systemImage: "square.and.arrow.up")
                    }
                    .disabled(working)
                    Text("Writes this signer's leaf certificate as .pem and .crt so a lab or distributor can issue a KDM addressed to AlphaDCP. Only the certificate is exported — never the private key.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                // Unlike the certificate export above, this carries the
                // private key: it is how a facility puts its one signer on
                // each of its stations.
                Section(String(localized: "Other stations")) {
                    SignerTransferControls(onSignerChanged: {
                        identity = DCPSigner.currentIdentity()
                        orgName = DCPSigner.organization
                    })
                    .id(signerChanges)
                    .disabled(working)
                }
            }
            .formStyle(.grouped)

            if working { HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Working…").font(.caption) } }
            if let status {
                Label(status, systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "xmark.octagon.fill")
                    .foregroundStyle(.red).font(.caption).textSelection(.enabled)
            }

            HStack { Spacer(); Button(String(localized: "Done")) { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear { identity = DCPSigner.currentIdentity() }
    }

    private func regenerate() {
        working = true; status = nil; errorMessage = nil
        let org = orgName.trimmingCharacters(in: .whitespaces)
        Task {
            do {
                // The signer it replaces is moved aside, not deleted: it may
                // be the facility's own, and every DKDM addressed to it opens
                // only with its key. "Restore a Replaced Signer" puts it back.
                _ = try await Task.detached(priority: .userInitiated) {
                    try SignerTransfer.live.replacing { _ = try DCPSigner.regenerate(organization: org) }
                }.value
                identity = DCPSigner.currentIdentity()
                signerChanges += 1
                NotificationCenter.default.post(name: .dcpSignerDidChange, object: nil)
                status = String(localized: "Regenerated self-signed signer for “\(org)”.")
            } catch {
                errorMessage = error.localizedDescription
            }
            working = false
        }
    }

    private func exportCertificate() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Export Here")
        panel.message = String(localized: "Choose a folder to write the signer certificate (.pem and .crt)")
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        working = true; status = nil; errorMessage = nil
        Task {
            do {
                let files = try await Task.detached(priority: .userInitiated) {
                    try DCPSigner.shared().exportLeafCertificate(toDirectory: dir)
                }.value
                status = String(localized: "Exported \(files.map { $0.lastPathComponent }.joined(separator: ", ")).")
            } catch {
                errorMessage = error.localizedDescription
            }
            working = false
        }
    }

    private func importSigner() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowsOtherFileTypes = true
        panel.message = String(localized: "Select the signer's private key + certificate chain (PEM files, or the folder containing them)")
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let urls = panel.urls
        working = true; status = nil; errorMessage = nil
        Task {
            do {
                // Moved aside first and put back if the import fails — a
                // wrong set of PEMs changes nothing — and kept if it works.
                try await Task.detached(priority: .userInitiated) {
                    try SignerTransfer.live.replacing {
                        _ = try DCPSigner.importChain(from: urls)
                        SignerTransfer.adoptOrganization()
                    }
                }.value
                identity = DCPSigner.currentIdentity()
                orgName = DCPSigner.organization
                signerChanges += 1
                NotificationCenter.default.post(name: .dcpSignerDidChange, object: nil)
                status = String(localized: "Imported signer installed and verified. Future signed exports and KDMs use it.")
            } catch {
                errorMessage = error.localizedDescription
            }
            working = false
        }
    }
}

// MARK: - Empty-track popover

private struct EmptyTrackPopover: View {
    @ObservedObject var document: AlphaDCPDocument
    var onAdded: (Int) -> Void

    @State private var selectedTag = "fr"
    @State private var trulyEmpty = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("New Empty Subtitle Track")
                .font(.headline)
            Picker(String(localized: "Language"), selection: $selectedTag) {
                ForEach(ISDCFLanguageTable.allTextLanguages, id: \.rfc5646Tag) { entry in
                    Text("\(entry.dcncLanguage) (\(entry.rfc5646Tag))").tag(entry.rfc5646Tag)
                }
            }
            .frame(width: 280)
            Toggle(String(localized: "Truly empty (some servers reject zero-cue assets)"),
                   isOn: $trulyEmpty)
            HStack {
                Spacer()
                Button(String(localized: "Add Track")) {
                    document.addEmptyDCPSubtitleTrack(
                        language: LanguageCode(selectedTag), trulyEmpty: trulyEmpty)
                    onAdded(document.subtitleDocument.tracks.count - 1)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .frame(width: 320)
    }
}

// MARK: - Naming helper sheet (ISDCF registry dropdowns)

/// An editable field with a preset dropdown: the registry values are offered
/// as quick-picks, but the field is free text so the user can type anything
/// (a custom aspect, an unlisted territory, a bespoke studio code). Autofill
/// never locks the value.
private struct NamingComboField: View {
    let title: String
    @Binding var value: String
    let options: [(code: String, name: String)]
    var prompt: String? = nil
    /// Shown on hover over the field NAME — see `FieldLabel`. These fields are
    /// named for the DCNC convention rather than for what they mean, so the
    /// name alone only helps someone who already knows the answer.
    var help: String? = nil

    var body: some View {
        LabeledContent {
            HStack(spacing: 4) {
                TextField(title, text: $value, prompt: prompt.map { Text($0) })
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(minWidth: 120)
                Menu {
                    ForEach(options, id: \.code) { opt in
                        Button(opt.name.isEmpty ? opt.code : "\(opt.name) (\(opt.code))") {
                            value = opt.code
                        }
                    }
                } label: {
                    Image(systemName: "chevron.down")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(String(localized: "Choose from the standard values"))
            }
        } label: {
            FieldLabel(title, help: help)
        }
    }
}

struct ISDCFNamingSheet: View {
    @ObservedObject var naming: ISDCFNameModel
    var standard: DCPStandard
    var fallbackTitle: String
    /// False when there is no existing OV to reference (picture and sound all
    /// come from linked media): only an OV can be named then.
    var allowsVersionFile: Bool = true
    @Environment(\.dismiss) private var dismiss

    /// Read from the model, not passed in: the sheet used to receive the export
    /// panel's value and show it read-only, so a name could be previewed as a
    /// VF — the export default — with no way to say otherwise without closing
    /// the sheet and finding the picker on the panel behind it.
    private var packageType: String { allowsVersionFile ? naming.packageType : "OV" }

    private var previewName: String {
        naming.builder(standard: standard, packageType: packageType,
                       fallbackTitle: fallbackTitle).build()
    }

    /// DCNC audio-language quick-picks: "No dialogue" plus every audio-capable
    /// language in the registry.
    private var audioLanguageOptions: [(code: String, name: String)] {
        [("XX", String(localized: "No dialogue"))]
            + ISDCFLanguageTable.allLanguages
                .filter(\.isAudioCapable)
                .compactMap { entry in entry.dcncTag.map { ($0, entry.dcncLanguage) } }
    }

    /// DCNC subtitle-language quick-picks: "None" plus every text language.
    private var subtitleLanguageOptions: [(code: String, name: String)] {
        [("XX", String(localized: "None"))]
            + ISDCFLanguageTable.allTextLanguages
                .compactMap { entry in entry.dcncTag.map { ($0, entry.dcncLanguage) } }
    }

    var body: some View {
        VStack(spacing: 0) {
            // EasyDCP-style colored segmented preview: each ISDCF field in its
            // own color with the field label underneath, wrapping as needed.
            coloredPreview
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 10)

            // DaVinci-style two-column form: content & language on the left,
            // release/package on the right.
            HStack(alignment: .top, spacing: 0) {
                Form {
                    Section(String(localized: "Content")) {
                        HelpTextField(String(localized: "Title"), text: $naming.title,
                                      prompt: "AQuietSea",
                                      help: String(localized: "The film's title as it appears in the package name. No spaces or punctuation — DCNC allows letters and digits, and words are run together (AQuietSea)."))
                        NamingComboField(title: String(localized: "Type"),
                                         value: $naming.contentType,
                                         options: ISDCFNameBuilder.contentTypes,
                                         help: String(localized: "The DCNC content type: FTR a feature, TLR a trailer, SHR a short, TST a test. It is the first field after the title and what a booth sorts by."))
                        // The same number as ST 429-16's <VersionNumber>: the
                        // panel keeps the two in step, so editing it here edits
                        // the CPL metadata. 1 is omitted from the name, which is
                        // what an absent modifier already means. DCNC's grammar
                        // allows a single digit only, so 10+ can be carried in
                        // the metadata but not stated in the name.
                        Stepper(value: $naming.versionNumber, in: 1...9) {
                            LabeledContent(String(localized: "Version"),
                                           value: naming.versionNumber == 1 && !naming.showsVersionOne
                                             ? String(localized: "1 (not shown in the name)")
                                             : String(naming.versionNumber))
                        }
                        .help(String(localized: "The version of this content — FTR-2 is the second version. Written to the CPL as ST 429-16 VersionNumber, and kept in step with the metadata editor."))
                        if naming.versionNumber == 1 {
                            Toggle(String(localized: "Show version 1 in the name"), isOn: $naming.showsVersionOne)
                                .help(String(localized: "Off, version 1 is left implied (SHR). On, it is written (SHR-1)."))
                        }
                        if let rate = naming.frameRate, rate != 24 {
                            LabeledContent(String(localized: "Frame rate"),
                                           value: String(localized: "\(Int(rate)) fps (from the composition)"))
                        }
                        Picker(String(localized: "Dimension"), selection: $naming.dimension) {
                            ForEach(ISDCFNameBuilder.dimensions, id: \.code) {
                                Text($0.name).tag($0.code)
                            }
                        }
                        HelpTextField(String(localized: "Custom modifiers"), text: $naming.customModifiers,
                                      prompt: "1",
                                      help: String(localized: "Free-form modifier token(s) appended to the content type, written as typed — AltCut gives FTR-AltCut, ALTCUT gives FTR-ALTCUT."))
                        NamingComboField(title: String(localized: "Aspect ratio"),
                                         value: $naming.aspectRatio,
                                         options: ISDCFNameBuilder.aspectRatios,
                                         prompt: "F-185")
                            .help(String(localized: "Container letter then the image ratio ×100 — F (flat 1.85), S (scope 2.39) or C (full 1.90), and any 1–3 digit ratio. The two can differ: F-133 is 1.33 content inside the flat container. Type a value the list does not offer."))
                        // Free text is the point — the list cannot hold every
                        // ratio — so say when what was typed is not a field the
                        // convention allows, rather than letting a typo ship.
                        if !ISDCFNameBuilder.isValidAspectField(naming.aspectRatio) {
                            Label(String(localized: "Not a DCNC aspect field — expected F, S or C, optionally followed by a 1–3 digit ratio (F-185, S-266)."),
                                  systemImage: "exclamationmark.triangle")
                                .font(.caption2).foregroundStyle(.orange)
                        }
                    }
                    Section(String(localized: "Language (audio-subtitles)")) {
                        NamingComboField(title: String(localized: "Audio"),
                                         value: $naming.audioLanguage,
                                         options: audioLanguageOptions,
                                         prompt: "EN",
                                         help: String(localized: "Language of the SOUND, as an ISDCF code — EN, FR, IT. The first half of the name's language pair."))
                        NamingComboField(title: String(localized: "Subtitles"),
                                         value: $naming.subtitleLanguage,
                                         options: subtitleLanguageOptions,
                                         prompt: "XX",
                                         help: String(localized: "Language of the SUBTITLES, as an ISDCF code. XX means none; a lower-case code (fr) means burnt-in rather than a subtitle track."))
                    }
                }
                Form {
                    Section(String(localized: "Territory & Rating")) {
                        NamingComboField(title: String(localized: "Territory"),
                                         value: $naming.territory,
                                         options: ISDCFNameBuilder.commonTerritories,
                                         prompt: "INT",
                                         help: String(localized: "The territory this release is for, as an ISDCF code — BE, FR, INT for international. It drives the CPL's ReleaseTerritory too."))
                        HelpTextField(String(localized: "Rating (optional)"), text: $naming.rating,
                                      prompt: "12",
                                      help: String(localized: "The certificate for this territory, as the local agency writes it — 12, PG-13. Left empty the field is dropped from the name."))
                    }
                    Section(String(localized: "Release")) {
                        NamingComboField(title: String(localized: "Audio config"),
                                         value: $naming.audioConfig,
                                         options: ISDCFNameBuilder.audioConfigs,
                                         prompt: "51",
                                         help: String(localized: "How the sound is laid out: 10 mono, 20 stereo, 51 for 5.1, 71 for 7.1. It has to match the channels actually in the sound track file."))
                        NamingComboField(title: String(localized: "Resolution"),
                                         value: $naming.resolution,
                                         options: ISDCFNameBuilder.resolutions.map { ($0, "") },
                                         prompt: "2K",
                                         help: String(localized: "Picture resolution: 2K, 4K. What the essence really is, not what it was mastered from."))
                        HelpTextField(String(localized: "Studio"), text: $naming.studio,
                                      prompt: "CBT",
                                      help: String(localized: "Three- or four-letter code for the studio or distributor releasing the film."))
                        HelpTextField(String(localized: "Facility"), text: $naming.facility,
                                      prompt: "CBT",
                                      help: String(localized: "Three- or four-letter code for the house that mastered this package — yours."))
                    }
                    Section(String(localized: "Package")) {
                        LabeledContent(String(localized: "Standard")) {
                            Text(standard == .interop ? "InterOp" : "SMPTE")
                                .foregroundStyle(.secondary)
                        }
                        if allowsVersionFile {
                            Picker(String(localized: "Package"), selection: $naming.packageType) {
                                Text("Version File (VF)").tag("VF")
                                Text("Original Version (OV)").tag("OV")
                            }
                            .pickerStyle(.segmented)
                            .help(String(localized: "The same choice as the export panel's — they are one value, so setting it here sets what the export writes."))
                        } else {
                            LabeledContent(String(localized: "Package"), value: String(localized: "Original Version (OV)"))
                                .help(String(localized: "A Version File references an existing DCP's picture and sound. This project's come from linked media, so it can only be an Original Version."))
                                .onAppear { naming.packageType = "OV" }
                        }
                        // Offered only for a VF: an OV is by definition the one
                        // original. Mirrors the export panel's stepper, because
                        // it is the same stored value.
                        if naming.packageType == "VF" {
                            Stepper(value: $naming.packageVersion, in: 0...9) {
                                LabeledContent(String(localized: "Package version"),
                                               value: naming.packageVersion == 0
                                                 ? String(localized: "None (VF)")
                                                 : String(localized: "VF-\(String(naming.packageVersion))"))
                            }
                            .help(String(localized: "Numbers this version file — VF-1, VF-2 — so several VFs cut against one OV can be told apart."))
                        }
                    }
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Text(previewName)
                    .font(.caption.monospaced())
                    .lineLimit(2)
                    .textSelection(.enabled)
                Spacer()
                // One button: the name is what this sheet is for, and it is
                // pasted into a delivery form or an email next.
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(previewName, forType: .string)
                    dismiss()
                } label: {
                    Label(String(localized: "Copy & Close"), systemImage: "doc.on.doc")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .help(String(localized: "Copy the generated package name to the clipboard and close."))
            }
            .padding(12)
        }
        .frame(width: 780, height: 640)
    }

    // MARK: Colored segmented preview

    /// EasyDCP-ish per-field palette, cycled if the field count ever grows.
    private static let segmentColors: [Color] = [
        .red, .cyan, .green, .blue, .orange, .purple,
        .orange, .mint, .green, .red, .blue, .yellow,
    ]

    /// The full name on ONE colored line (each field its own color), a thin
    /// rule underneath, then the field labels staggered on two rows with a
    /// thin guide tick connecting each segment to its label (EasyDCP-style).
    /// A greedy de-overlap pass keeps labels from colliding in any language.
    private var coloredPreview: some View {
        let segments = naming.builder(standard: standard,
                                      packageType: packageType,
                                      fallbackTitle: fallbackTitle).segments()
        let nameFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .bold)
        let labelFont = NSFont.systemFont(ofSize: 8)
        let charW = ("0" as NSString).size(withAttributes: [.font: nameFont]).width

        // Segment label centers (in name characters → points).
        struct LabelBox { let text: String; let row: Int; let segCenter: CGFloat
                          var left: CGFloat; let width: CGFloat }
        var boxes: [LabelBox] = []
        var charOffset: CGFloat = 0
        for (i, seg) in segments.enumerated() {
            let center = (charOffset + CGFloat(seg.value.count) / 2) * charW
            let text = labelFor(seg.field)
            let width = (text as NSString).size(withAttributes: [.font: labelFont]).width
            boxes.append(LabelBox(text: text, row: i % 2, segCenter: center,
                                  left: center - width / 2, width: width))
            charOffset += CGFloat(seg.value.count + 1)   // + the "_" separator
        }
        // De-overlap each row independently (labels can only shift right).
        for row in 0...1 {
            var rightEdge: CGFloat = -.infinity
            for i in boxes.indices where boxes[i].row == row {
                if boxes[i].left < rightEdge + 3 { boxes[i].left = rightEdge + 3 }
                rightEdge = boxes[i].left + boxes[i].width
            }
        }

        return VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topLeading) {
                // One continuous colored name line.
                HStack(spacing: 0) {
                    ForEach(Array(segments.enumerated()), id: \.offset) { i, seg in
                        Text(seg.value)
                            .foregroundStyle(Self.segmentColors[i % Self.segmentColors.count])
                        if i < segments.count - 1 {
                            Text("_").foregroundStyle(.secondary)
                        }
                    }
                }
                .font(Font(nameFont as CTFont))
                .lineLimit(1)
                // The rule under the name (EasyDCP's baseline).
                Rectangle()
                    .fill(Color.secondary.opacity(0.45))
                    .frame(height: 0.5)
                    .offset(y: 21)
                // Guide ticks: segment center → label center.
                Canvas { ctx, _ in
                    for box in boxes {
                        var p = Path()
                        p.move(to: CGPoint(x: box.segCenter, y: 0))
                        p.addLine(to: CGPoint(x: box.left + box.width / 2,
                                              y: box.row == 0 ? 6 : 20))
                        ctx.stroke(p, with: .color(.secondary.opacity(0.45)), lineWidth: 0.5)
                    }
                }
                .frame(height: 26)
                .offset(y: 21)
                // Staggered labels.
                ForEach(Array(boxes.enumerated()), id: \.offset) { i, box in
                    Text(box.text)
                        .font(Font(labelFont as CTFont))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .offset(x: box.left, y: box.row == 0 ? 28 : 42)
                }
            }
            .frame(height: 56, alignment: .topLeading)
            HStack {
                Spacer()
                Text("\(previewName.count) characters")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }

    private func labelFor(_ field: ISDCFNameBuilder.ISDCFField) -> String {
        switch field {
        case .title: return String(localized: "Title")
        case .contentType: return String(localized: "Content Type")
        case .aspectRatio: return String(localized: "Aspect Ratio")
        case .language: return String(localized: "Language")
        case .territoryRating: return String(localized: "Territory/Rating")
        case .audio: return String(localized: "Audio")
        case .resolution: return String(localized: "Resolution")
        case .studio: return String(localized: "Studio")
        case .date: return String(localized: "Date")
        case .facility: return String(localized: "Facility")
        case .standard: return String(localized: "Standard")
        case .packageType: return String(localized: "Package Type")
        }
    }
}

/// Minimal wrap-flow layout for the segmented name preview: lays subviews
/// left to right, wrapping to a new row when the row would exceed the
/// proposed width.
private struct ISDCFFlowLayout: Layout {
    var spacing: CGFloat = 0
    var rowSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, usedWidth: CGFloat = 0
        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + rowSpacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            usedWidth = max(usedWidth, x)
        }
        return CGSize(width: usedWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + rowSpacing
                rowHeight = 0
            }
            sub.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: .unspecified)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
