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
    /// Write `subtitleLanguage` in the case it holds: set when it was seeded
    /// from a parsed name (`ISDCFNameParser.subtitleField`), where a
    /// lower-case code means burned-in subtitles, and when the operator
    /// types the code in the helper (`typeSubtitleLanguage`), whose help
    /// says the same. Off for a code set by the app (a track's language).
    @Published var preservesSubtitleCase = false
    /// The language field's caption suffix — CCAP, OCAP, OPNCAP — or empty.
    @Published var captions = ""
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
        b.preservesSubtitleCase = preservesSubtitleCase
        b.captions = captions
        // Typing 001 or choosing United Kingdom stores the name code
        // (`DCPReleaseTerritory.nameInput`). AlphaShared's builder writes the
        // registry's name code whatever is stored, so an imported `…_GB_…`
        // name is re-exported `…_UK_…`.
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

    /// The name the fields were last read from. Internal so the naming
    /// helper's Cancel can put it back with the fields (`Fields`).
    var seededFrom: String?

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
        preservesSubtitleCase = false; captions = ""
        audioConfig = "51"; resolution = "2K"; studio = "ALS"; facility = "ALS"
        packageVersion = 0; packageType = "OV"
        seededFrom = nil
    }

    /// `compositionRate` is the edit rate of the composition the name is
    /// for, when known: a last modifier that equals it is the FrameRate slot
    /// (see below); any other number stays a modifier.
    /// `stored`: the Metadata tab of the CPL the name is for — its
    /// territory is the field's when the name has no territory token.
    ///
    /// True when it read the name; false when it had already, or there is
    /// none to read.
    @discardableResult
    func seed(from compositionTitle: String?, compositionRate: Int? = nil,
              stored: DCPCPLMetadata? = nil) -> Bool {
        guard let compositionTitle, compositionTitle != seededFrom else { return false }
        // "CPL 2" is the label a new CPL is given, not a name: parsed, it
        // became the film's title and the package was written "Cpl2_FTR_…",
        // over the project's name the helper had been given (#7).
        guard !DCPPackageName.isUnnamedCPLTitle(compositionTitle) else { return false }
        // Every field starts from the defaults, not from the name read
        // before: read for another name, the helper kept the previous one's
        // rating, 3D and modifiers, and a name with no studio before its date
        // kept the previous project's resolution and sound, and the package
        // kept a territory read from another CPL's title. Two are not the
        // name's to reset: OV or VF is the export's, and the frame rate is
        // the composition's — each caller sets it from the CPL it reads
        // (`ExportNaming.prepare`, `openNamingHelper`,
        // `adoptProjectVersionAndRate`).
        let keptPackageType = packageType, keptRate = frameRate
        reset()
        packageType = keptPackageType; frameRate = keptRate
        // The territory, in order: the name's own token, whatever it is (a
        // title's territory is never replaced unasked); else what this CPL
        // stores (a house default from Settings ▸ Metadata reaches it there);
        // else none. `INT` stays the default of a project no name was read
        // for yet (`reset`), as it was.
        territory = ""
        seededFrom = compositionTitle
        let parsed = ISDCFNameParser.parse(compositionTitle)
        if let v = parsed.title { title = v }
        // The content type's modifiers the parser does not model (RedBand,
        // a chain, Temp…) are the helper's custom modifiers: read back, so a
        // name made with them is not re-read without them.
        let nameFields = compositionTitle.split(separator: "_")
        if nameFields.count >= 4, let type = parsed.contentType,
           nameFields[1].split(separator: "-").first.map({ $0.uppercased() }) == type {
            var tokens = nameFields[1].split(separator: "-").dropFirst().map(String.init)
            if let v = parsed.versionNumber, tokens.first == "\(v)" { tokens.removeFirst() }
            // A `3D` after a custom modifier is not read by the parser (it
            // stops at the modifier): it is still the dimension, not dropped.
            if parsed.dimension == nil,
               let stated = tokens.first(where: { ["2D", "3D"].contains($0.uppercased()) }) {
                dimension = stated.uppercased()
            }
            tokens.removeAll { ["2D", "3D"].contains($0.uppercased()) }
            if let rate = parsed.frameRate, tokens.last == "\(rate)" { tokens.removeLast() }
            // The builder writes the custom modifiers BEFORE the frame rate
            // (`FTR-AltCut-25`), and the shared parser stops at the first
            // token it does not know, so it never reaches the rate. Left in
            // the modifiers, the rate was written twice once the helper took
            // the composition's (`FTR-AltCut-25-25`). Only a last token that
            // IS the composition's rate is taken for it: any number of two
            // digits or more was, and `FTR-Restored-2024` showed "2024 fps"
            // while `TLR-Teaser-30` at 24 fps lost its `-30`.
            // Not at 24 fps: the builder never writes 24, so `FTR-Cut-24`
            // taken for the rate would lose its `-24` when rebuilt.
            if parsed.frameRate == nil, let compositionRate, compositionRate != 24, let last = tokens.last,
               last.allSatisfy(\.isNumber), Int(last) == compositionRate, !tokens.dropLast().isEmpty {
                let rate = compositionRate
                tokens.removeLast()
                frameRate = rate
            }
            customModifiers = tokens.joined(separator: "-")
        }
        if let v = parsed.contentType { contentType = v }
        if let v = parsed.dimension { dimension = v }   // else as read above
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
        // The subtitle part as written (`FR`, `fr`, `FR-NL`, `FR+nl`): its case
        // is information, so it is written back as it came.
        //
        // A name with a language field decides all three of its parts, the
        // ones it leaves out included: read after an `EN-fr-CCAP` name, a
        // plain `EN-FR` one kept the caption suffix (and would have kept the
        // lower-case rule), and nothing in the helper clears either.
        if parsed.languageField != nil {
            if let v = parsed.subtitleField { subtitleLanguage = v }
            preservesSubtitleCase = parsed.subtitleField != nil
            captions = parsed.captions ?? ""
        }
        // The name's code, as the helper stores and shows it: the shared
        // builder writes a stored `GB` as `_UK_` and `001` as `_INT_`, so the
        // field holds what will be written (`DCPReleaseTerritory.nameInput`).
        if let v = parsed.territory {
            territory = DCPReleaseTerritory.nameInput(v)
        } else if let stored {
            start(from: stored)
        }
        if let v = parsed.rating { rating = v }
        if let v = parsed.audioConfig { audioConfig = v }
        if let v = parsed.resolution { resolution = v }
        if let v = parsed.studio { studio = v }
        if let v = parsed.facility { facility = v }
        // studio _ DATE _ facility, by what stands there: a resolution or an
        // audio configuration before the date is no studio (the parser takes
        // whatever stands there), and an empty slot is an empty field.
        let slots = ExportNameCheck.slots(of: compositionTitle)
        if slots[.date] != nil {
            studio = slots[.studio] ?? ""
            facility = slots[.facility] ?? ""
        }
        // With no studio, the parser takes the token before the date for it
        // and misses the sound or the resolution that stands there.
        if parsed.audioConfig == nil, let v = slots[.audio] { audioConfig = v }
        if parsed.resolution == nil, let v = slots[.resolution] { resolution = v.uppercased() }
        return true
    }
}

/// The export window's sections, in the order they are drawn.
///
/// A section that holds a choice changing what pressing Export does comes
/// before the Export button's section; after it come only the result and
/// tools that act on another package. "Validate with ClairMeta after export"
/// sat under the button and was missed (GitHub issue cobaltfilms/AlphaDCP#40);
/// `ExportPanelOrderTests` keeps it from going back.
enum ExportPanelSection: CaseIterable, Hashable {
    case source, composition, subtitles, naming, signingAndEncryption, afterExport
    case export
    case qualityControl, keyDelivery

    /// Holds a choice that changes what the export writes or does next.
    var decidesTheExport: Bool {
        switch self {
        case .source, .composition, .subtitles, .naming, .signingAndEncryption, .afterExport:
            return true
        case .export, .qualityControl, .keyDelivery:
            return false
        }
    }
}

/// The data-rate field of the export window.
///
/// A number field cannot tell a value that was typed from a value left as it
/// stood, and here the difference counts: before any rate is chosen the
/// field shows a default, and writing that down would make an edited project
/// of one nobody touched. So the field keeps its own text. A number typed
/// in it is chosen at once — the Export button does not take the cursor out
/// of a field, and a rate that showed without being the one exported would
/// be worse than no field. Typing the value that was showing chooses it too:
/// the keystrokes pass through other numbers on the way. Passing through
/// the field changes no text and chooses nothing.
struct PictureBitRateField: View {
    @ObservedObject var document: AlphaDCPDocument
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField(String(localized: "Picture data rate"), text: $text)
            .labelsHidden()
            .multilineTextAlignment(.trailing)
            .frame(width: 48)
            .focused($focused)
            .onAppear { showTheRate() }
            .onChange(of: document.pictureBitRateMbps) { shown in
                // The slider, Reset to Default, another project, or a typed
                // number held at DCI's ceiling. "05" stays as typed while
                // it means the rate on show.
                if Self.number(in: text) != shown { text = String(shown) }
            }
            .onChange(of: text) { newText in
                guard let rate = Self.rateTyped(newText, whileShowing: document.pictureBitRateMbps)
                else { return }
                document.choosePictureBitRate(rate)
            }
            .onChange(of: focused) { isFocused in
                if !isFocused { showTheRate() }
            }
            .onSubmit { showTheRate() }
    }

    static func number(in text: String) -> Int? {
        Int(text.trimmingCharacters(in: .whitespaces))
    }

    /// The rate a text in the field asks for, or nil when it asks for none:
    /// no number, a number below 1, or the rate on show — which is also
    /// every text this view writes into the field itself.
    static func rateTyped(_ text: String, whileShowing shown: Int) -> Int? {
        guard let value = number(in: text), value >= 1, value != shown else { return nil }
        return value
    }

    /// Back to the rate in force: an emptied field, letters, "05".
    private func showTheRate() {
        text = String(document.pictureBitRateMbps)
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
    /// The package the "Queued" line is about, until its job has finished.
    @State private var queuedOutput: URL?
    @State private var lastWarnings: [String] = []
    @State private var errorMessage: String?
    @AppStorage("dcpAutoProxy") private var autoProxy = true
    @State private var addSilentAudio = false
    @State private var silentChannels = 6
    @AppStorage("dcpSignPackage") private var signPackage = true
    // No `dcpEncrypt` default here any more: whether the package is encrypted
    // is the project's choice (`document.encryptPackage`), the one the main
    // window sets and shows. A per-Mac switch beside it could say the
    // opposite, and did not travel with the project.
    @AppStorage("dcpValidateAfterExport") private var validateAfterExport = true
    @Environment(\.consoleAccent) private var accent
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
        // Everything that decides what the export does comes before the
        // Export button, and the button is the last control of its section
        // (GitHub issue cobaltfilms/AlphaDCP#40: "run QC after export" sat
        // under the button and was missed). What follows it is the result,
        // or tools that act on some other package.
        Form {
            ForEach(ExportPanelSection.allCases, id: \.self) { section in
                self.section(section)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            naming.seed(from: document.dcpComposition?.title,
                        compositionRate: document.dcpComposition?.editRateNum,
                        stored: document.store.project.cplMetadata)
            adoptProjectVersionAndRate()
        }
        // A key-folder check still waited for when the window closes is
        // abandoned: its answer, whenever it comes, asks and queues nothing.
        .onDisappear { keyCheck.abandon() }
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
        //
        // Encryption is no longer switched off behind the operator's back when
        // the media mode or the package type changes: it is the project's
        // choice, and the media mode follows it (see `effectiveMediaMode`).
    }

    @ViewBuilder
    private func section(_ section: ExportPanelSection) -> some View {
        switch section {
        case .source:               sourceSection
        case .composition:          compositionSection
        case .subtitles:            subtitleSection
        case .naming:               namingSection
        case .signingAndEncryption: securitySection
        case .afterExport:          afterExportSection
        case .export:               exportSection
        case .qualityControl:       qcSection
        case .keyDelivery:          kdmSection
        }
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
            LabeledContent(String(localized: "Package")) {
                PackageTypeSwitch(selection: $naming.packageType,
                                  allowsVersionFile: document.store.project.canBeVersionFile)
            }
            .onAppear { if !document.store.project.canBeVersionFile { naming.packageType = "OV" } }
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
            if effectivePackageType == "OV" {
                if document.dcpComposition != nil, essenceIsAllLinked {
                    // Nothing to copy or rewrap: every picture and sound comes
                    // from a linked video or WAV and is encoded at export.
                    Text("Picture and sound are encoded from the linked media when the DCP is exported, into new MXF track files.")
                        .font(.caption).foregroundStyle(.secondary)
                    pictureBitRateControl
                } else if document.dcpComposition != nil {
                    // Shows the mode the export will use: when encryption or
                    // Bv2.1 decides it, the operator's own choice is kept
                    // underneath and comes back when that reason goes away.
                    Picker(String(localized: "Media"),
                           selection: Binding(get: { effectiveMediaMode },
                                              set: { mediaMode = $0 })) {
                        Text("Copy MXF").tag(DCPPackageWriter.MediaMode.copy)
                        Text("Rewrap MXF").tag(DCPPackageWriter.MediaMode.rewrap)
                    }
                    .pickerStyle(.segmented)
                    .disabled(mediaModeIsForced)
                    .onAppear { if exportProfile.enforcesBv21 { mediaMode = .rewrap } }
                    .onChange(of: exportProfile) { p in if p.enforcesBv21 { mediaMode = .rewrap } }
                    Text(exportProfile.enforcesBv21
                         ? String(localized: "Bv2.1 requires a rewrap: the sound has to be re-laid into the 16-channel container RDD 52 §10.3.1 specifies, and copying cannot change a container.")
                         : encryption.forcesRewrap(hasSourceMedia: true)
                         ? String(localized: "Encryption requires a rewrap: Copy MXF would put the source picture and sound in the package as they are, unencrypted.")
                            .appendingSentence(DCPExportEncryptionText.newIdentity)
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
                    PictureBitRateField(document: document)
                    Text(verbatim: "Mb/s")
                        .foregroundStyle(.secondary)
                }
            }
            Text("Pictures made from linked videos are encoded at this rate when the DCP is exported. DCI allows up to 250 Mb/s; a lower rate makes a smaller package at some cost in detail.")
                .font(.caption).foregroundStyle(.secondary)
            if document.store.project.pictureBitRateIsTheContainersDefault {
                // The slider has one value and a project can hold pictures
                // of both containers: the rule is said, not left to it.
                // `Int(…)` so that the localisation checker reads the two
                // values as the integers they are (`%lld`, as Swift keys them).
                Text("No rate chosen: a 2K picture is encoded at \(Int(DCPPackagingOptions.defaultPictureBitRateMbps(for: .k2))) Mb/s, a 4K picture at \(Int(DCPPackagingOptions.defaultPictureBitRateMbps(for: .k4))) Mb/s. A rate set here is used for every picture.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if document.pictureBitRateIsChosen {
                // The way back to "no rate chosen": without it a slider
                // touched once kept its rate for good.
                HStack {
                    Spacer()
                    Button(String(localized: "Reset to Default")) { document.resetPictureBitRate() }
                        .controlSize(.small)
                }
            }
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
        // Before the names: a CPL that cannot be written as it was built is
        // not worth naming first.
        if let foreign = foreignEssenceReasons.first {
            return foreign
        }
        // A CPL is written under its own name, and a label is not one; a
        // name that contradicts this export is not written either
        // (`ExportNameCheck`).
        let issues = exportNames.nameIssues
        if let unnamed = issues.first(where: \.unnamed) {
            return String(localized: "“\(unnamed.current)” is not named yet: a title of the form “CPL n” is the label a new CPL is given, not a name, so it is not written. Name it in the reel editor, or use the name proposed for it below.")
        }
        if issues.contains(where: \.contradicts) {
            return String(localized: "Some names say something this export does not do. Update them below before exporting.")
        }
        if let duplicate = duplicateCPLReason {
            return duplicate
        }
        // Asked for and impossible: written anyway it would be a clear
        // package the operator believes is encrypted.
        if encryption.refusal == .interop {
            return String(localized: "This project is marked to be encrypted at export, but an InterOp package cannot be encrypted. Switch the standard to SMPTE, or turn encryption off.")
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

    /// The CPLs this export concerns that do not play the first CPL's
    /// picture and sound, one message each. The writer takes ONE picture and
    /// ONE sound — the first CPL's — and writes every CPL over them, so such
    /// a CPL came out with another film's essence, or with none
    /// (`DCPSharedEssence`).
    ///
    /// An export from ticked subtitle tracks writes each track over that same
    /// picture and sound, so there it is asked of the CPL each ticked track
    /// belongs to: a track of the second CPL of an imported package is that
    /// CPL's subtitle, and it was written under the first CPL's film.
    private var foreignEssenceReasons: [String] {
        guard let first = document.dcpComposition else { return [] }
        let project = document.store.project
        let tracks = document.subtitleDocument.tracks
        // The ticks that still count, as `prepareExport` reads them.
        let offered = Set(offeredTrackIndices)
        let ticked = selectedTrackIndices.sorted().filter {
            tracks.indices.contains($0) && offered.contains($0)
        }
        let concerned: [DCPComposition]
        if compositionDrivenSubtitles || ticked.isEmpty {
            concerned = exportedCompositions
        } else {
            let owners = Set(ticked.flatMap { ExportWindowRequests.owners(of: tracks[$0].id, in: project) })
            concerned = project.compositions.filter { owners.contains($0.uuid) }
        }
        return DCPSharedEssence.mismatches(in: concerned, against: first, project: project)
            .map(\.message)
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
                // CPLs exported together share their picture and sound
                // (`DCPSharedEssence`), so two without a subtitle are the
                // same CPL twice — and the sentence must not speak of a
                // subtitle neither of them has.
                if comp.reels.allSatisfy({ $0.subtitle == nil }) {
                    return String(localized: "CPL \(first + 1) and CPL \(i + 1) have identical content (the same picture and sound, and no subtitle) — modify one before exporting.")
                }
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
            // The folder, first: the name set in the main window's Package
            // row, or the one CPL's, or the helper's for several (#39).
            if !perTrackVFPreview {
                LabeledContent(String(localized: "Package folder")) {
                    Text(plannedPackageFolderName)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .lineLimit(2)
                }
                .help(String(localized: "The package folder's name, from the Package row at the top of the main window's Compositions list."))
            }
            // One CPL per selected track — generated from the helper's
            // fields with each track's subtitle language, editable in place.
            let tracks = document.subtitleDocument.tracks
            // What is written, in every mode that writes one CPL per
            // composition — the re-export of an imported package included,
            // where nothing is assigned in the reel editor.
            if exportNames.compositionDriven {
                // Show the name each CPL will actually be written under, not
                // the helper's raw field: the language segment is derived from
                // the subtitles assigned to that CPL, so a field reading
                // "IT-EN" beside a package written as "IT-XX" is exactly the
                // confusion this replaces. What is listed here is what lands
                // on disk.
                ForEach(exportedCompositions, id: \.uuid) { comp in
                    HStack(spacing: 6) {
                        Text(verbatim: compositionCPLName(for: comp))
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .lineLimit(2)
                        if DCPPackageName.isUnnamedCPLTitle(comp.title) {
                            Text("not named yet")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }
                }
                if includeSubtitleFreeCPL, effectivePackageType == "OV",
                   document.dcpComposition != nil {
                    Text(subtitleFreeCPLName())
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .lineLimit(2)
                }
                Text("Each CPL is written under its own name, as the main window and the reel editor show it.")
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
                naming.seed(from: document.dcpComposition?.title,
                        compositionRate: document.dcpComposition?.editRateNum,
                        stored: document.store.project.cplMetadata)
                // Seed the language from what the CPLs actually carry. Seeding
                // from the panel's ticked tracks gave "XX" in a
                // composition-driven project (nothing is ticked there), so the
                // helper opened claiming no subtitles for a package full of them.
                // …and without undoing what the name just read says of them
                // (`EN-fr`, `FR-NL`, a caption suffix).
                ExportNaming.setSubtitleLanguage(
                    exportNames.compositionDriven
                        ? (exportedCompositions.first.map(compositionSubtitleDCNC) ?? subtitleDCNC)
                        : subtitleDCNC,
                    on: naming)
                showingNamingSheet = true
            }
        }
    }

    private func cplName(for track: Track) -> String {
        exportNames.cplName(for: track)
    }

    /// CPL name for the subtitle-free "XX" composition.
    private func subtitleFreeCPLName() -> String {
        exportNames.subtitleFreeCPLName
    }

    /// The names, kinds and metadata this export writes — one value, which
    /// the list above, the checks below and the export itself all read.
    private var exportNames: ExportWindowRequests {
        ExportWindowRequests(project: document.store.project, naming: naming,
                             tracks: document.subtitleDocument.tracks, standard: standard,
                             packageType: effectivePackageType,
                             exportedCompositions: exportedCompositions,
                             selectedTracks: exportableSelectedTracks,
                             cplNameOverrides: cplNameOverrides,
                             compositionDrivenSubtitles: compositionDrivenSubtitles,
                             includeSubtitleFreeCPL: includeSubtitleFreeCPL,
                             separateVFPerTrack: separateVFPerTrack,
                             essenceChannels: { AlphaDCPModel.cachedSoundChannelCount(of: $0) },
                             copiedTitles: document.copiedCPLTitles)
    }

    /// Corrections typed over the proposed ones, by name.
    @State private var nameEdits: [ExportWindowRequests.NameTarget: String] = [:]
    /// The names the operator asked to be dated today. A date is never
    /// changed unasked: it is part of a name somebody approved.
    @State private var namesDatedToday: Set<ExportWindowRequests.NameTarget> = []
    /// The check of the key destinations made when Export is pressed, while
    /// it is waited for: the Export button shows it and stops it, and an
    /// answer that comes after Stop, another Export or the window's closing
    /// is not applied (`KeyCheckSession`).
    @StateObject private var keyCheck = KeyCheckSession()
    /// The notices whose correction the operator ticked, by row. A notice is
    /// never applied unasked: it is not this export's to refuse.
    @State private var noticesApplied: [ExportWindowRequests.NameTarget: Set<ExportNameCheck.Field>] = [:]

    /// A row Update Names writes: every refused one, and a notice or a date
    /// only once it is ticked.
    private func isWritten(_ issue: ExportWindowRequests.NameIssue) -> Bool {
        issue.blocks || namesDatedToday.contains(issue.id)
            || !(noticesApplied[issue.id] ?? []).isEmpty
    }

    /// Every name the export would write that is not named yet, contradicts
    /// this export or is dated another day: `current → corrected`, the
    /// differing fields said, each correction editable. Update Names writes
    /// the refused ones, and the dated ones that are ticked — never a name
    /// nothing is wrong with.
    @ViewBuilder
    private var nameIssuesList: some View {
        let issues = exportNames.nameIssues
        if !issues.isEmpty {
            ForEach(issues) { issue in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: issue.current)
                        .font(.caption.monospaced())
                        .strikethrough(isWritten(issue))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                    if isWritten(issue) {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.turn.down.right")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            TextField("", text: Binding(
                                get: {
                                    nameEdits[issue.id]
                                        ?? issue.proposed(datedToday: namesDatedToday.contains(issue.id),
                                                          applying: noticesApplied[issue.id] ?? [])
                                },
                                set: { nameEdits[issue.id] = $0 }))
                                .textFieldStyle(.plain)
                                .font(.caption.monospaced())
                        }
                    }
                    if !issue.note.isEmpty {
                        Text(issue.note)
                            .font(.caption2)
                            .foregroundStyle(issue.blocks ? Color.orange : Color.secondary)
                    }
                    // Said, never refused: each with the correction of the
                    // NAME it offers, applied only when ticked.
                    ForEach(issue.notices, id: \.field) { notice in
                        Text(notice.note)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let offer = notice.offer {
                            Toggle(String(localized: "Change the name: write \(offer)"), isOn: Binding(
                                get: { noticesApplied[issue.id]?.contains(notice.field) ?? false },
                                set: { ticked in
                                    var applied = noticesApplied[issue.id] ?? []
                                    if ticked { applied.insert(notice.field) } else { applied.remove(notice.field) }
                                    noticesApplied[issue.id] = applied.isEmpty ? nil : applied
                                    // The proposal changed under what was typed.
                                    nameEdits[issue.id] = nil
                                }))
                                .toggleStyle(.checkbox)
                                .font(.caption2)
                                .help(String(localized: "Only the name changes. The Metadata tab and the picture are not touched; unticked, the name is written as it is."))
                        }
                    }
                    if issue.dateIsNotToday {
                        Toggle(String(localized: "Date it today"), isOn: Binding(
                            get: { namesDatedToday.contains(issue.id) },
                            set: { ticked in
                                if ticked {
                                    namesDatedToday.insert(issue.id)
                                } else {
                                    namesDatedToday.remove(issue.id)
                                }
                                // The proposal changed under what was typed.
                                nameEdits[issue.id] = nil
                            }))
                            .toggleStyle(.checkbox)
                            .font(.caption2)
                            .help(String(localized: "Replace the date in this name with today's. Unticked, the name keeps the date it has."))
                    }
                }
            }
            if issues.contains(where: isWritten) {
                HStack {
                    Spacer()
                    Button(String(localized: "Update Names")) { updateNames(issues) }
                        .help(String(localized: "Write the corrected names above: every name this export refuses, and the changes ticked. CPL titles change in one undo step (⌘Z)."))
                }
            }
        }
    }

    /// The one action: CPL titles in one undo step, the names the helper
    /// makes (ticked tracks, the "XX" CPL) as names typed over them here.
    /// Only the rows shown with a correction — a name that is merely dated
    /// another day is left alone unless its date was ticked.
    private func updateNames(_ issues: [ExportWindowRequests.NameIssue]) {
        let written = ExportWindowRequests.namesToWrite(issues, edits: nameEdits,
                                                        datedToday: namesDatedToday,
                                                        applying: noticesApplied)
        for (key, name) in written.overrides { cplNameOverrides[key] = name }
        nameEdits = [:]
        namesDatedToday = []
        noticesApplied = [:]
        if !written.titles.isEmpty { document.useNames(written.titles) }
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
        ExportWindowRequests.dcncLanguage(for: track)
    }

    private var subtitleDCNC: String {
        let tracks = document.subtitleDocument.tracks
        guard let first = selectedTrackIndices.sorted().first,
              tracks.indices.contains(first) else { return "XX" }
        return dcncLanguage(for: tracks[first])
    }

    /// Picture stored/active dimensions from the source picture asset's
    /// ScreenAspectRatio ("2048 858") — nil for subtitle-only OVs.
    /// What the composition's sound is measured as, for `DCPSoundStatement`.
    ///
    /// The same probe Update DCP and the Metadata tab make
    /// (`DCPSoundInputs.probe`, the first reel that has a sound track file):
    /// the CPL's `MainSoundConfiguration` has to describe the essence, and a
    /// guess produced a package whose name said 71, whose essence had eight
    /// channels and whose metadata said 5.1. The silent track counts only when
    /// it is actually added — to a package with no sound — as the request
    /// below adds it; it used to stand in for a real sound whenever the box was
    /// ticked.
    private func soundInputs(composition: DCPComposition?) -> DCPSoundInputs {
        DCPSoundInputs.probe(composition,
                             silentTrackChannels: (addSilentAudio && sourceHasNoSound) ? silentChannels : nil)
    }

    private var sourceHasNoSound: Bool {
        DCPSoundInputs.addsSilentTrack(to: document.dcpComposition)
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
        ExportWindowRequests.hasReelEditorSubtitles(in: document.store.project)
    }

    /// The subtitle-language DCNC code for one composition's CPL: the
    /// composition's explicit language when set in the reel editor (including
    /// "XX"), else its first authored project track's language, else "XX".
    private func compositionSubtitleDCNC(for comp: DCPComposition) -> String {
        ExportNaming.subtitleDCNC(for: comp, tracks: document.subtitleDocument.tracks)
    }

    /// The single CPL name for one composition of a composition-driven export.
    private func compositionCPLName(for comp: DCPComposition) -> String {
        exportNames.cplName(for: comp)
    }

    /// The folder this export will write, as listed at the top of Naming.
    private var plannedPackageFolderName: String {
        exportNames.plannedPackageFolderName ?? ""
    }

    /// Ticked and still offered, as `export` reads them.
    private var exportableSelectedTracks: [Int] {
        let tracks = document.subtitleDocument.tracks
        let offered = Set(offeredTrackIndices)
        return selectedTrackIndices.sorted().filter {
            tracks.indices.contains($0) && offered.contains($0)
        }
    }

    /// One VF per ticked track: a package each, so there is no single folder
    /// to show.
    private var perTrackVFPreview: Bool { exportNames.perTrackVF }

    /// Copy is not a choice when the media has to be re-laid: Bv2.1 changes the
    /// container. (Sound from WAVs no longer forces it — Import Audio wraps
    /// WAVs into track files, so every sound on a reel can be copied.)
    /// Encryption takes the choice away too: copied track files would ship in
    /// the clear (see `DCPExportEncryption.mediaMode`).
    private var mediaModeIsForced: Bool {
        exportProfile.enforcesBv21
            || encryption.forcesRewrap(hasSourceMedia: writesSourceMedia)
    }

    /// An OV carrying the composition's picture and sound — the only package
    /// whose media mode encryption can change. A VF references the OV's.
    private var writesSourceMedia: Bool {
        effectivePackageType == "OV" && document.dcpComposition != nil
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
        encryption.mediaMode(chosen: mediaMode,
                             enforcesBv21: exportProfile.enforcesBv21,
                             essenceIsAllLinked: essenceIsAllLinked,
                             hasSourceMedia: writesSourceMedia)
    }

    /// What the export will encrypt. Read from the project's own choice —
    /// the value the main window sets and badges — with this window's
    /// standard and package type, which are what the request is built from.
    /// The same question the Findings strip and the main window ask
    /// (`DCPExportEncryption.forExport`), with this window's standard and
    /// track selection.
    private var encryption: DCPExportEncryption {
        DCPExportEncryption.forExport(project: document.store.project,
                                      wantsVersionFile: packageType == "VF",
                                      standard: standard,
                                      writesOwnEssence: writesOwnEssence)
    }

    /// What this export would encrypt if the project were marked: what the
    /// first-export question is about.
    private var encryptionIfAsked: DCPExportEncryption {
        DCPExportEncryption.forExport(project: document.store.project,
                                      wantsVersionFile: packageType == "VF",
                                      standard: standard,
                                      writesOwnEssence: writesOwnEssence,
                                      requested: true)
    }

    /// The operator chose, on this Mac, to export this project unencrypted.
    private var recordedUnencrypted: Bool {
        !document.encryptPackage
            && EncryptionDefaults.current.isRecordedUnencrypted(document.store.project.id)
    }

    private var nothingToEncryptText: String {
        let isVF = effectivePackageType == "VF"
        return isVF
            ? String(localized: "Nothing to encrypt in this VF: it writes no subtitle track file, and its picture and sound stay as they are in the Original Version. It is exported unencrypted.")
            : String(localized: "Nothing to encrypt in this package: it writes no track file. It is exported unencrypted.")
    }

    /// Whether a package that encrypts only what it writes (a VF, a
    /// subtitle-only OV) writes any track file at all: a subtitle, or a
    /// generated silent sound. One with none has nothing to encrypt, and is
    /// not called encrypted.
    private var writesOwnEssence: Bool {
        if addSilentAudio && sourceHasNoSound { return true }
        if compositionDrivenSubtitles
            || (selectedTrackIndices.isEmpty && document.dcpComposition != nil) {
            return exportedCompositions.contains { $0.reels.contains { $0.subtitle != nil } }
        }
        return !selectedTrackIndices.isEmpty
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

    private var isdcfName: String { exportNames.isdcfName }

    // MARK: Signing & encryption

    /// Signing and encryption, together: an encrypted package is always
    /// signed, and both are about who may open the package rather than about
    /// what is in it.
    private var securitySection: some View {
        Section(String(localized: "Signing & Encryption")) {
            Toggle(String(localized: "Encrypt (AES-128)"),
                   isOn: Binding(get: { document.encryptPackage },
                                 set: { document.encryptPackage = $0 }))
                // Off and InterOp: nothing to offer. On and InterOp: left
                // enabled, because turning it off is the way out.
                .disabled(standard != .smpte && !document.encryptPackage)
                .help(effectivePackageType == "VF"
                      ? String(localized: "Encrypts the essence this Version File writes — its subtitle track files. Picture and sound come from the Original Version and keep whatever state they have there. A KDM is required to play it back; the content keys are saved beside the package and are the only way to issue one later.")
                      : String(localized: "Encrypts ALL essence — picture, sound and subtitles (the media is AES-encrypted during the rewrap pass). A KDM is required to play it back. The content keys are saved as a .dcpdig key file, where you choose below, and in this Mac's key store — keep the key file safe, it is the only way to issue KDMs on another workstation."))
            encryptionNotice
            if encryption.isEncrypting {
                // Where those keys land is a house policy, so it is settled
                // here — at the moment encryption is chosen — and remembered
                // for the next export.
                DCPKeyFileDestinationsView()
                    .padding(.leading, 20)
            }

            // An encrypted package is signed whatever this says (the writer
            // is handed a signer either way), so the switch shows it.
            Toggle(String(localized: "Sign CPL and PKL"),
                   isOn: encryption.isEncrypting ? .constant(true) : $signPackage)
                .disabled(encryption.isEncrypting)
                .help(String(localized: "Adds an XML digital signature with the signer certificate — required for encrypted deliveries and expected by many servers. A DCI-compliant self-signed chain is generated on first use; import a facility/registered signer via Manage Signer."))
            if encryption.isEncrypting {
                Text("An encrypted DCP is always signed.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if signPackage || encryption.isEncrypting {
                Button {
                    showingSignerSheet = true
                } label: {
                    Label(String(localized: "Manage Signer…"), systemImage: "signature")
                }
                .buttonStyle(.link)
            }
        }
    }

    /// The plain sentence issue #9 asked for: whether this DCP will be
    /// encrypted, what that covers, and what it means for playing it.
    @ViewBuilder
    private var encryptionNotice: some View {
        if encryption.refusal == .interop {
            Label(String(localized: "This project is marked to be encrypted at export, but an InterOp package cannot be encrypted. Switch the standard to SMPTE, or turn encryption off."),
                  systemImage: "lock.trianglebadge.exclamationmark")
                .font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        } else if encryption.isEncrypting {
            VStack(alignment: .leading, spacing: 4) {
                Label {
                    Text(encryptedHeadline)
                        .fontWeight(.semibold)
                } icon: {
                    Image(systemName: "lock.fill")
                }
                .foregroundStyle(accent.color)
                Text("A KDM is needed to play it. The content keys are written to a .dcpdig key file — required to issue KDMs. Keep it safe and out of the DCP.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                // The operator had Copy MXF: encryption takes it away, and
                // with it the package's identity.
                if encryption.forcesRewrap(hasSourceMedia: writesSourceMedia),
                   !essenceIsAllLinked, mediaMode == .copy {
                    Label(DCPExportEncryptionText.newIdentity, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if effectivePackageType == "VF", !encryption.writesOnlyReferencedKeys {
                    Label(String(localized: "Subtitles only: the picture and sound this VF references stay as they are in the Original Version."),
                          systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(8)
            .background(accent.color.opacity(0.10), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(accent.color.opacity(0.40), lineWidth: 1))
        } else if encryption.nothingToEncrypt {
            Label(nothingToEncryptText, systemImage: "lock.open")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if standard != .smpte {
            Text("Encryption needs a SMPTE package.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Text("Off: the package is written in the clear. Encryption is saved with the project: File ▸ Encrypt DCP at Export (All Assets), or right-click any asset or CPL in the main window.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        // Why there was no question at the first export, said where the
        // choice is made.
        if recordedUnencrypted {
            Label(String(localized: "This project was set to export unencrypted on this Mac."),
                  systemImage: "lock.open")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var encryptedHeadline: String {
        if encryption.writesOnlyReferencedKeys {
            return String(localized: "Nothing new is encrypted: this VF references the Original Version's encrypted picture and sound. Its key file is written; a KDM for this VF is needed to play it.")
        }
        return encryption.coverage == .allEssence
            ? String(localized: "This DCP will be encrypted: picture, sound and subtitles.")
            : String(localized: "This DCP will be encrypted: its subtitle track files.")
    }

    // MARK: After export

    /// What happens to the package once it is written. Above the Export
    /// button, because it decides what pressing it does: under the button it
    /// read as a separate tool and was missed (GitHub issue
    /// cobaltfilms/AlphaDCP#40).
    private var afterExportSection: some View {
        Section(String(localized: "After Export")) {
            Toggle(String(localized: "Validate with ClairMeta after export"),
                   isOn: $validateAfterExport)
                .help(String(localized: "Runs the open-source ClairMeta DCP validator on the package as soon as it's written, catching schema, signature, hash and naming issues before delivery."))
            // Also what the checks under Quality Control use; it is here
            // because the QC after export is the one most often run.
            Toggle(String(localized: "Deep subtitle-content inspection"),
                   isOn: $deepAnalysis)
                .help(String(localized: "When on, the bundled asdcp-unwrap and asdcp-info tools are put on the ClairMeta PATH so it can unwrap and probe the subtitle MXFs (the full ~288-check suite). When off, only the fast schema/signature/naming checks run — useful for a quick sanity check."))
            if !DCPValidator.isAvailable {
                Label(String(localized: "ClairMeta not found — install with: pip3 install clairmeta"),
                      systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Export

    /// What this export will do, said once more, then the button — the last
    /// control of the form. Everything under it is a result, or a tool that
    /// acts on another package.
    private var exportSection: some View {
        Section(String(localized: "Export")) {
            if compositionDrivenSubtitles {
                Label(String(localized: "Subtitles are assigned per reel in the reel editor — one composition (CPL) per CPL tab is exported using those assignments (the track list above is ignored)."),
                      systemImage: "film.stack")
                    .font(.caption).foregroundStyle(.secondary)
            }
            // Said again beside the button: it is the last thing read before
            // pressing it.
            if encryption.isEncrypting {
                Label(String(localized: "Encrypted DCP — a KDM will be needed to play it."),
                      systemImage: "lock.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accent.color)
            }
            if validateAfterExport {
                Label(String(localized: "ClairMeta validates the package as soon as it is written."),
                      systemImage: "checkmark.seal")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Label(String(localized: "No QC after export."), systemImage: "seal")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("Authoring runs in the render queue (right) — progress and completion appear there.")
                .font(.caption).foregroundStyle(.secondary)
            // Why the button is disabled, above it: read before reaching it.
            if let reason = exportDisabledReason {
                Label(reason, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            nameIssuesList
            // A folder whose check, started by an earlier press, has still
            // not answered: this press waits for that same check.
            if let note = keyCheck.stillCheckingNote {
                Label(note, systemImage: "hourglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                // The console's primary button, as in the main window's
                // toolbar: the one action this window leads to.
                Button {
                    if keyCheck.isChecking {
                        // Stop: the check may still be waiting on a dead
                        // share, but its answer is no longer listened to.
                        keyCheck.abandon()
                    } else {
                        exportDCP()
                    }
                } label: {
                    if keyCheck.isChecking {
                        Label(String(localized: "Checking the key folders…"), systemImage: "xmark.circle")
                            .labelStyle(.titleAndIcon)
                            .fixedSize()
                    } else {
                        Label(String(localized: "Export DCP…"), systemImage: "shippingbox")
                            .labelStyle(.titleAndIcon)
                            .fixedSize()
                    }
                }
                .buttonStyle(.console(.primary, height: 24))
                .disabled(exportDisabledReason != nil && !keyCheck.isChecking)
                .keyboardShortcut(.defaultAction)
                .help(!keyCheck.isChecking ? "" : String(localized: "The folders chosen for the content keys are checked before the export is queued. Click to stop: nothing is queued."))
            }

            if let lastResult = shownResult {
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

    /// Checks of a package other than the one being written, and the QC run
    /// in progress — the one after an export included.
    private var qcSection: some View {
        Section(String(localized: "Quality Control")) {
            HStack {
                if let imported = document.importedPackageURL {
                    Button {
                        qc.start(packageURL: imported, deep: deepAnalysis,
                                 sessionKeys: document.sourceContentKeysByID,
                                 owner: document.store.project.id)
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
            QCWaitingLine(session: qc)
        }
    }

    /// `lastResult`, unless it is the "Queued" line of a job that has since
    /// failed or been cancelled: the line stayed, in green with a tick,
    /// under a queue row saying the export had failed. A job cleared from
    /// the queue is no longer "in the render queue on the right" either.
    private var shownResult: String? {
        guard let lastResult else { return nil }
        guard let queued = queuedOutput else { return lastResult }
        guard let job = model.jobs.last(where: { DCPJobQueue.samePackage($0.outputURL, queued) }) else {
            return nil
        }
        switch job.state {
        case .failed, .cancelled: return nil
        case .waiting, .running, .cancelling, .finished: return lastResult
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
    private func runQC(on packageURL: URL, projectID: UUID?) {
        // With a check already running this one waits its turn, and its
        // queue row says so (`DCPQCSession.startAfterExport`).
        let model = model
        qc.startAfterExport(packageURL: packageURL, deep: deepAnalysis,
                            sessionKeys: document.sourceContentKeysByID,
                            projectID: projectID,
                            isStale: { model.isBeingWritten(packageURL) },
                            record: { model.setQC($0, forPackageAt: packageURL) }) { report, saved in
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
            queuedOutput = nil
            lastResult = String(localized: "Imported \(result.composition.title) (\(result.composition.reels.count) reels).")
            naming.seed(from: result.composition.title, compositionRate: result.composition.editRateNum,
                        stored: document.store.project.cplMetadata(for: result.composition.uuid))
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

    /// What the export window hands the writer, built without asking anything
    /// and before a folder is chosen: every refusal is said first, and the
    /// requests can be checked by a test (`ExportRequestTests`).
    struct PanelExport {
        /// Unsigned: `DCPExportSigning` attaches the signer once the export
        /// is going ahead.
        var requests: [DCPPackageWriter.Request]
        var versionCount: Int
        var encrypting: Bool
        /// Signing was asked for, or is implied by encryption.
        var needsSigner: Bool
        var preExportWarnings: [String]
        var overruns: [String]
        var undeliverableSubtitles: [String]
    }

    enum PreparedExport {
        case nothingToExport
        /// The one-time question for a project made before encryption was a
        /// project setting, on a Mac whose old switch was on.
        case needsEncryptionChoice(EncryptionQuestion.Effect)
        case refused([String])
        case ready(PanelExport)
    }

    func prepareExport() -> PreparedExport {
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
        guard compositionDriven || !selected.isEmpty else { return .nothingToExport }

        // Before anything is built: the answer changes the requests.
        let ifAsked = encryptionIfAsked
        if EncryptionDefaults.current.questionIsDue(projectID: document.store.project.id,
                                                    isMarked: document.encryptPackage,
                                                    couldEncrypt: ifAsked) {
            return .needsEncryptionChoice(EncryptionQuestion.effect(
                of: ifAsked,
                copiesSourceMedia: writesSourceMedia && effectiveMediaMode == .copy))
        }
        if encryption.refusal == .interop {
            return .refused([String(localized: "This project is marked to be encrypted at export, but an InterOp package cannot be encrypted. Switch the standard to SMPTE, or turn encryption off.")])
        }
        // The button says so already (`exportDisabledReason`); asked again
        // here because this is where the requests are made.
        let foreign = foreignEssenceReasons
        guard foreign.isEmpty else { return .refused(foreign) }

            // What the packages are — folders, CPL names, kinds, metadata —
            // `ExportWindowRequests`, the value the window lists above.
            var built = exportNames.build(
                mediaMode: effectiveMediaMode,
                // The sound track file's own layout unless a routing states
                // it, and its rate when nobody stated one (`DCPSoundStatement`).
                sound: { soundInputs(composition: $0) },
                reelSubtitles: { comp, warnings, undeliverable, written in
                    buildCompositionReelSubtitles(composition: comp, tracks: tracks,
                                                  warnings: &warnings,
                                                  undeliverable: &undeliverable,
                                                  writtenTrackIDs: &written)
                })
            var preExportWarnings = built.warnings
            let undeliverableSubtitles = built.undeliverable
            let writtenTrackIDs = built.writtenTrackIDs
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
            // The project's choice. The media mode already follows it — an OV
            // with track files is rewrapped — and InterOp is refused before
            // the button can be pressed (`exportDisabledReason`).
            let encrypting = encryption.isEncrypting
            // The signer is attached by the caller, once it is known the
            // export goes ahead — see `DCPExportSigning`.
            let subtitleLayout = subtitleLayoutForExport
            var markerWarnings: [String] = []
            let markers = composition.map {
                document.markersForExport(composition: $0, warnings: &markerWarnings)
            } ?? [:]
            preExportWarnings.append(contentsOf: markerWarnings)
            for index in built.requests.indices {
                var request = built.requests[index]
                request.fontData = fontData
                request.silentAudioChannels = (addSilentAudio && sourceHasNoSound) ? silentChannels : nil
                // Unsigned here: `DCPExportSigning` attaches the signer once
                // the export is going ahead.
                request.signer = nil
                request.encrypt = encrypting
                request.subtitleLayout = subtitleLayout
                request.markers = markers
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
                built.requests[index] = request
            }
            let requests = built.requests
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
                return .refused(rateProblems + [ExportBlockerAlert.rewrapAdvice])
            }
            // A conformed video beside its own sound: picture and sound drift
            // apart, and nothing chosen in this window brings them back
            // (`DCPConformedSound`). The export used to write it and call it
            // done; only a validator, afterwards, said otherwise.
            // Asked of the CPL whose picture and sound are written — the
            // first one — and not of every CPL: the others share them, or
            // were refused above, and a pair that is in no CPL of this export
            // must not stop it.
            let project = document.store.project
            let written = composition.map { [$0] } ?? checked
            let speedProblems = written.flatMap {
                DCPConformedSound.findings(in: $0, project: project).map(\.message)
            }
            guard speedProblems.isEmpty else { return .refused(speedProblems) }
            // A linked video or sound file that is gone, or cannot be opened:
            // said now. It used to be found when its reel's turn came — the
            // reels before it encoded in full first — and the line written
            // for it here was only shown with a result the job never had.
            // Not for a Version File, which makes no track file of its own.
            if requests.contains(where: { $0.mediaMode != .reference }) {
                // Off this thread and for five seconds at most: a file on a
                // share that has gone away must not freeze the window.
                let missing = DCPSourceMaterializer.blockers(
                    for: written.filter(DCPSourceMaterializer.needsMaterializing), in: project, within: 5)
                guard missing.isEmpty else { return .refused(missing) }
            }
            let overruns = requests.flatMap {
                DCPPackageWriter.subtitleOverruns(in: $0).map(\.message)
            }
            return .ready(PanelExport(requests: requests,
                                      versionCount: built.versionCount,
                                      encrypting: encrypting,
                                      needsSigner: signPackage || encrypting,
                                      preExportWarnings: preExportWarnings,
                                      overruns: overruns,
                                      undeliverableSubtitles: undeliverableSubtitles))
    }

    private func exportDCP() {
        // The names below are built from the CPLs' titles.
        document.commitPendingEdits()
        var prepared = prepareExport()
        if case .needsEncryptionChoice(let effect) = prepared {
            guard EncryptionQuestion.ask(document: document, effect: effect) else { return }
            prepared = prepareExport()
        }
        let built: PanelExport
        switch prepared {
        case .nothingToExport, .needsEncryptionChoice:
            return
        case .refused(let reasons):
            ExportBlockerAlert.refuse(reasons)
            return
        case .ready(let value):
            built = value
        }
        // "An encrypted DCP is always signed" is a fact, not a hope: with no
        // signer to be had, an encrypted export is refused here, before a
        // folder is chosen or a byte written.
        let signedRequests: [DCPPackageWriter.Request]
        switch DCPExportSigning.attach(to: built.requests, needed: built.needsSigner,
                                       encrypting: built.encrypting,
                                       obtain: { try DCPSigner.shared() }) {
        case .success(let requests): signedRequests = requests
        case .failure(let refusal):
            ExportBlockerAlert.refuse([refusal.message])
            return
        }
        guard ExportBlockerAlert.confirm(built.overruns) else { return }
        // A subtitle that cannot reach the package is never a line in the
        // warnings after a "QC passed": the operator decides now, and if
        // they go ahead the reason stays on screen beside the result.
        guard ExportBlockerAlert.confirmLeavingSubtitlesOut(built.undeliverableSubtitles) else { return }
        let preExportWarnings = built.preExportWarnings + built.undeliverableSubtitles
        let composition = document.dcpComposition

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


            // Never into a folder that is already there. The writer would
            // write into it without a word, and a cancelled job cannot clean
            // up a folder it did not make (DCPJobQueue.Cancellation) — which
            // left a partial MXF inside somebody's package. Asked here, before
            // the job exists; the names of exports still in the queue count as
            // taken too, because their folders are not on disk yet.
            let destination = DCPExportDestination.resolve(
                names: signedRequests.map(\.packageName), in: directory,
                reserved: model.reservedFolderNames(in: directory))
            guard ExportDestinationAlert.confirm(destination.renames, in: directory) else { return }
            var requests = signedRequests
            for index in requests.indices {
                requests[index].packageName = destination.names[index]
            }

            // What queues the job, once the key destinations are settled.
            let settled = requests
            let queueExport: @MainActor (Set<String>) -> Void = { agreedKeyDestinations in
            let requests = settled
            let versionCount = built.versionCount
            let encrypting = built.encrypting
            // Queue the authoring on the shared render queue (same serial
            // runner as video exports) so it's managed + non-blocking.
            let title = requests.count > 1
                ? String(localized: "DCP · \(requests.count) Version Files")
                : String(localized: "DCP · \(requests[0].packageName)")
            let versionText = "\(versionCount)"
            var detailParts = [String(localized: "\(standard.displayName) · \(versionText) composition(s)")]
            if encrypting && encryption.writesOnlyReferencedKeys {
                detailParts.append(String(localized: "references encrypted OV · key file"))
            } else if encrypting {
                detailParts.append(String(localized: "encrypted"))
            } else if encryption.nothingToEncrypt {
                detailParts.append(String(localized: "nothing to encrypt"))
            }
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
            let queue = model
            // The project as it is now: by the time the job ends another
            // one may be open.
            let exportingProject = document.store.project.id
            model.enqueueDCP(
                title: title, detail: detail, outputURL: firstOut,
                outputURLs: requests.map { directory.appendingPathComponent($0.packageName) },
                projectID: exportingProject,
                cancellableWrite: { report, cancellation in
                    // A chosen key destination that cannot be written is said
                    // before anything is encoded — sources are made into track
                    // files below, before the writer's own check — and the
                    // operator can stop there (KeyDestinationQuestion). What
                    // was agreed to when Export was pressed is not asked again;
                    // a destination that has failed since is.
                    let keyQuestion = KeyDestinationQuestion.Asker(
                        agreed: agreedKeyDestinations,
                        stop: { queue.cancelRunning(cancellation) })
                    if let encrypted = settledRequests.first(where: { $0.encrypt && $0.standard == .smpte }) {
                        let problems = try DCPKeyBundle.checkDestinations(
                            besides: directory.appendingPathComponent(encrypted.packageName),
                            destinations: encrypted.keyDestinations)
                        if !problems.isEmpty {
                            keyQuestion.tell(problems)
                            try cancellation.check()
                        }
                    }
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
                        request.keyDestinationProblems = { keyQuestion.tell($0) }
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
                    queuedOutput = nil
                    lastResult = urls.count > 1
                        ? String(localized: "\(urls.count) Version Files written.")
                        : String(localized: "DCP written: \(urls[0].lastPathComponent)")
                    NSWorkspace.shared.activateFileViewerSelecting(urls)
                    if shouldQC, let first = urls.first { runQC(on: first, projectID: exportingProject) }
                })
            lastResult = String(localized: "Queued — see the render queue on the right.")
            queuedOutput = firstOut
            errorMessage = nil
            }

            // A chosen key destination that cannot take the content keys is
            // asked about now, while the operator is here — not when the job
            // starts, which behind a queued export is hours later. Stop queues
            // nothing. The job checks again when it starts and asks only
            // about a destination that was not failing now.
            //
            // The check writes a file in each destination, durably, and reads
            // it back. Off the main thread and off the cooperative pool, one
            // probe per folder (`KeyDestinationProbes`): a key folder on a
            // share that has gone away answers after minutes, and the window
            // froze for as long. The Export button says it is checking and
            // stops it; stopped, replaced by another press or the window
            // closed, the answer is dropped — nothing is asked, nothing is
            // queued.
            guard let encrypted = requests.first(where: { $0.encrypt && $0.standard == .smpte }) else {
                queueExport([])
                return
            }
            keyCheck.check(package: directory.appendingPathComponent(encrypted.packageName),
                           destinations: encrypted.keyDestinations) { outcome in
                if let reason = outcome.failure {
                    // No destination can take the keys: the export would fail
                    // the moment it starts. Said now, and nothing is queued.
                    let alert = NSAlert()
                    alert.alertStyle = .critical
                    alert.messageText = reason
                    alert.runModal()
                    return
                }
                guard let agreed = KeyDestinationQuestion.askBeforeQueuing(outcome.problems) else { return }
                queueExport(agreed)
            }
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
    /// Applied when a value is typed and submitted: the territory field turns
    /// 001 into INT there, where the operator sees it, not at export.
    var normalize: ((String) -> String)? = nil
    /// The field's naming presets, offered first, with Save as Preset… and
    /// Manage Presets…; nil for a field that has none.
    var presets: NamingPresetActions? = nil

    var body: some View {
        LabeledContent {
            HStack(spacing: 4) {
                TextField(title, text: $value, prompt: prompt.map(NamingPlaceholder.text))
                    .onSubmit { if let normalize { value = normalize(value) } }
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(minWidth: 120)
                Menu {
                    if let presets {
                        // "CODE — description": the code is what is written.
                        ForEach(presets.presets) { preset in
                            Button(preset.menuTitle) { value = preset.code }
                        }
                        if !presets.presets.isEmpty, !options.isEmpty { Divider() }
                    }
                    ForEach(options, id: \.code) { opt in
                        Button(opt.name.isEmpty ? opt.code : "\(opt.name) (\(opt.code))") {
                            value = opt.code
                        }
                    }
                    if let presets {
                        Divider()
                        Button(String(localized: "Save as Preset…")) {
                            presets.request(.save(presets.list, code: value))
                        }
                        .disabled(presets.readOnly || value.trimmingCharacters(in: .whitespaces).isEmpty)
                        Button(String(localized: "Manage Presets…")) {
                            presets.request(.manage(presets.list))
                        }
                    }
                } label: {
                    Image(systemName: "chevron.down")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(options.isEmpty
                      ? String(localized: "Choose a preset")
                      : String(localized: "Choose from the standard values"))
            }
        } label: {
            FieldLabel(title, help: help)
        }
    }
}

struct ISDCFNamingSheet: View {
    @ObservedObject var naming: ISDCFNameModel
    /// The studio, facility, modifier and aspect presets — read when the
    /// helper opens, never copied into it.
    @ObservedObject var presets: NamingPresetsModel = .shared
    @State private var presetRequest: NamingPresetRequest?
    var standard: DCPStandard
    var fallbackTitle: String
    /// False when there is no existing OV to reference (picture and sound all
    /// come from linked media): only an OV can be named then.
    var allowsVersionFile: Bool = true
    /// What the name is for, opened from the name it fills (#8): "Use for
    /// the CPL" writes it there. Nil — the Export window's own helper — keeps
    /// Copy & Close.
    var purpose: NamingSheetPurpose?
    /// The title the helper opened on, and its fields as they were read:
    /// Use then writes only the fields changed in it (`NamingUse`). Nil —
    /// the Export window's helper — builds the whole name.
    var original: String? = nil
    var openedFields: ISDCFNameModel.Fields? = nil
    /// What the Export window checks the title against, read from the live
    /// project by whoever shows the sheet (`AlphaDCPModel.nameFacts(for:)`),
    /// never kept here: the rows under the fields are its notices.
    var nameFacts: ExportNameFacts? = nil
    /// The CPL's metadata, to say before Use what a studio or facility
    /// preset will change in it.
    var storedMetadata: DCPCPLMetadata? = nil
    var onUse: (String) -> Void = { _ in }
    var onCancel: () -> Void = {}
    @Environment(\.dismiss) private var dismiss

    /// Read from the model, not passed in: the sheet used to receive the export
    /// panel's value and show it read-only, so a name could be previewed as a
    /// VF — the export default — with no way to say otherwise without closing
    /// the sheet and finding the picker on the panel behind it.
    private var packageType: String { allowsVersionFile ? naming.packageType : "OV" }

    /// The title an empty Title field writes: the fallback, condensed as
    /// the name writes it.
    private var fallbackTitleToken: String {
        ISDCFNameBuilder(title: fallbackTitle).segments().first?.value ?? fallbackTitle
    }

    /// The whole name the fields build.
    private var previewName: String {
        naming.builder(standard: standard, packageType: packageType,
                       fallbackTitle: fallbackTitle).builtName()
    }

    /// "Date it today" and "Rebuild Name": off when the helper opens.
    @State private var datedToday = false
    @State private var rebuild = false
    /// Fields the operator asked to write although unchanged ("Write It"):
    /// their value differs from the title's, or the title has none.
    @State private var written: Set<NamingUse.Field> = []

    /// What Use writes, and why.
    private var outcome: NamingUse.Outcome {
        guard let openedFields else { return .built(previewName, .unnamed) }
        return NamingUse.outcome(original: original, opened: openedFields, current: naming.fields,
                                 builder: naming.builder(standard: standard, packageType: packageType,
                                                         fallbackTitle: fallbackTitle),
                                 written: written, facts: nameFacts,
                                 datedToday: datedToday, rebuild: rebuild)
    }

    /// Fields whose value as the helper opened is not what the title says.
    private var disagreements: [NamingUse.Field: NamingUse.Disagreement] {
        guard let openedFields, !rebuild else { return [:] }
        return NamingUse.disagreements(original: original, opened: openedFields, facts: nameFacts)
    }

    /// Under a field whose value is not what the title says: what the title
    /// says, and "Write It" — nothing is written for it unless asked, or
    /// unless the field is edited.
    @ViewBuilder
    private func disagreementRow(_ field: NamingUse.Field) -> some View {
        if let found = disagreements[field], let openedFields,
           !NamingUse.changedFields(from: openedFields, to: naming.fields).contains(field) {
            HStack(spacing: 8) {
                Label(found.said.map { String(localized: "The name says \($0)") }
                        ?? String(localized: "Not in the name"),
                      systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if found.canWrite {
                    // A notice writes its own correction (`EN-fr` for subtitles
                    // with no track, never `XX`), the one the Export window offers.
                    Button(written.contains(field) ? String(localized: "Don't Write It")
                           : found.offer.map { String(localized: "Write \($0)") } ?? String(localized: "Write It")) {
                        if written.contains(field) { written.remove(field) } else { written.insert(field) }
                    }
                    .controlSize(.small)
                    .help(found.notice == nil
                          ? String(localized: "Write this field's value into the name. Until then the name keeps what it says.")
                          : String(localized: "Write the Export window's correction into the name. Only the name changes: the Metadata tab is not touched."))
                }
            }
        }
    }

    /// The name shown large: what Use writes — or, while it waits for the
    /// operator to choose the whole name, the title as it stands.
    private var shownName: String { outcome.name ?? original ?? previewName }

    /// Opened on a convention name: Use changes it field by field.
    private var editsATitle: Bool {
        openedFields != nil && (original.map(ExportNameCheck.isISDCFShaped) ?? false)
    }

    /// Said above the name when Use does not simply change the fields.
    private var outcomeNotice: String? {
        switch outcome {
        case .built(_, .notAConventionName) where openedFields != nil:
            return String(localized: "This title is not a convention name; Use will replace it with:")
        default:
            return nil
        }
    }

    /// What Use also stores in the CPL's metadata through a studio or
    /// facility preset, when it changes the value stored (#4) — said before
    /// it happens, from the computation Use makes.
    private var presetFill: AlphaDCPModel.PresetMetadata {
        guard let openedFields, let storedMetadata, let name = outcome.name else {
            return AlphaDCPModel.PresetMetadata()
        }
        return AlphaDCPModel.presetMetadata(opened: openedFields, accepted: name,
                                            studios: presets.presets(.studio),
                                            facilities: presets.presets(.facility))
            .changing(storedMetadata)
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

    /// The panel's size, kept between openings (`NamingHelperLayout.Keys`).
    @AppStorage(NamingHelperLayout.Keys.width) private var storedWidth: Double = 0
    @AppStorage(NamingHelperLayout.Keys.height) private var storedHeight: Double = 0
    @State private var size: CGSize = .zero

    /// The convention's groups, in the order its fields are written:
    /// content, language, territory-rating, audio, resolution, studio and
    /// facility, standard, package type.
    private enum Group: CaseIterable {
        case content, language, territory, audio, resolution, studioFacility, standard, package
    }

    private var groups: [Group] { Group.allCases }

    /// Rows in each group, for sharing them out between the columns.
    private func weight(_ group: Group) -> Int {
        switch group {
        case .content: return 8
        case .language: return 4
        case .territory: return 3
        case .audio, .resolution, .standard: return 1
        case .studioFacility: return 2
        case .package: return naming.packageType == "VF" ? 2 : 1
        }
    }

    @ViewBuilder
    private func section(_ group: Group) -> some View {
        switch group {
        case .content: Section(String(localized: "Content")) { contentRows }
        case .language: Section(String(localized: "Language (audio-subtitles)")) { languageRows }
        case .territory: Section(String(localized: "Territory & Rating")) { territoryRows }
        case .audio: Section(String(localized: "Audio")) { audioRows }
        case .resolution: Section(String(localized: "Resolution")) { resolutionRows }
        case .studioFacility: Section(String(localized: "Studio & Facility")) { studioFacilityRows }
        case .standard: Section(String(localized: "Standard")) { standardRows }
        case .package: Section(String(localized: "Package")) { packageRows }
        }
    }

    var body: some View {
        let opening = NamingHelperLayout.openingSize(storedWidth: storedWidth, storedHeight: storedHeight,
                                                     visible: NSScreen.main?.visibleFrame.size)
        VStack(spacing: 0) {
            // The name is the panel's subject: large, each field's token in
            // its own colour over the field's name, wrapping between fields.
            namePreview
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, editsATitle ? 4 : 10)
            if editsATitle {
                nameChoices
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
            }

            // As many columns as the width holds — three, two, one — each a
            // run of whole groups, read down and on into the next.
            GeometryReader { proxy in
                let count = NamingHelperLayout.columnCount(forWidth: proxy.size.width)
                let runs = NamingHelperLayout.columns(weights: groups.map(weight), count: count)
                HStack(alignment: .top, spacing: NamingHelperLayout.columnSpacing) {
                    ForEach(runs, id: \.lowerBound) { run in
                        Form {
                            ForEach(groups[run], id: \.self) { group in section(group) }
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                if let purpose {
                    Text(purpose.heading)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .help(purpose.heading)
                }
                Spacer(minLength: 8)
                if let purpose {
                    useButtons(purpose)
                } else {
                    copyAndCloseButton
                }
            }
            .padding(12)
        }
        .frame(minWidth: NamingHelperLayout.minimumSize.width, idealWidth: opening.width,
               maxWidth: .infinity,
               minHeight: NamingHelperLayout.minimumSize.height, idealHeight: opening.height,
               maxHeight: .infinity)
        .background(GeometryReader { proxy in
            Color.clear
                .onAppear { size = proxy.size }
                .onChange(of: proxy.size) { _, new in size = new }
        })
        .task { await presets.reload() }
        .sheet(item: $presetRequest) { request in
            switch request {
            case .save(let list, let code):
                NamingPresetSaveSheet(model: presets, list: list, code: code)
            case .manage(let list):
                NamingPresetManageSheet(model: presets, list: list)
            }
        }
        // Kept when it closes, not at every step of a resize.
        .onDisappear {
            guard size.width >= NamingHelperLayout.minimumSize.width,
                  size.height >= NamingHelperLayout.minimumSize.height else { return }
            storedWidth = Double(size.width)
            storedHeight = Double(size.height)
        }
    }

    // MARK: The convention's groups

    @ViewBuilder
    private var contentRows: some View {
        NamingTextField(title: String(localized: "Title"), text: $naming.title,
                      // What an empty title writes, not an
                      // example the name does not carry.
                      placeholder: fallbackTitleToken,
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
        disagreementRow(.version)
        // Always there, so it can be found: on and fixed from
        // version 2, which the name always states.
        Toggle(String(localized: "Show version 1 in the name"), isOn: $naming.writesVersion)
            .disabled(!naming.canChooseToWriteVersion)
            .help(String(localized: "Off, version 1 is left implied (SHR). On, it is written (SHR-1)."))
        // Read from the composition, never typed: DCNC states it only when
        // it is not 24.
        if let rate = naming.frameRate {
            LabeledContent(String(localized: "Frame rate"),
                           value: rate == 24
                             ? String(localized: "24 fps — not written, the convention's default")
                             : String(localized: "\(Int(rate)) fps (from the composition)"))
        }
        Picker(String(localized: "Dimension"), selection: $naming.dimension) {
            ForEach(ISDCFNameBuilder.dimensions, id: \.code) {
                Text($0.name).tag($0.code)
            }
        }
        NamingComboField(title: String(localized: "Custom modifiers"), value: $naming.customModifiers,
                         options: [],
                         // Not "1": a 1 typed here is read back from the name
                         // as the version.
                         prompt: "AltCut",
                         help: String(localized: "Free-form modifier token(s) appended to the content type, written as typed — AltCut gives FTR-AltCut, ALTCUT gives FTR-ALTCUT."),
                         presets: presetActions(.customModifier))
        NamingComboField(title: String(localized: "Aspect ratio"),
                         value: $naming.aspectRatio,
                         options: ISDCFNameBuilder.aspectRatios,
                         prompt: "F-185",
                         presets: presetActions(.aspectRatio))
            .help(String(localized: "Container letter then the image ratio ×100 — F (flat 1.85), S (scope 2.39) or C (full 1.90), and any 1–3 digit ratio. The two can differ: F-133 is 1.33 content inside the flat container. Type a value the list does not offer."))
        // Free text is the point — the list cannot hold every
        // ratio — so say when what was typed is not a field the
        // convention allows, rather than letting a typo ship.
        disagreementRow(.aspect)
        if !ISDCFNameBuilder.isValidAspectField(naming.aspectRatio) {
            Label(String(localized: "Not a DCNC aspect field — expected F, S or C, optionally followed by a 1–3 digit ratio (F-185, S-266)."),
                  systemImage: "exclamationmark.triangle")
                .font(.caption2).foregroundStyle(.orange)
        }
    }

    @ViewBuilder
    private var languageRows: some View {
        NamingComboField(title: String(localized: "Audio"),
                         value: $naming.audioLanguage,
                         options: audioLanguageOptions,
                         prompt: "EN",
                         help: String(localized: "Language of the SOUND, as an ISDCF code — EN, FR, IT. The first half of the name's language pair."))
        disagreementRow(.audioLanguage)
        NamingComboField(title: String(localized: "Subtitles"),
                         // The case typed is kept: the help
                         // below says a lower-case code is
                         // burnt-in, and it was upper-cased.
                         value: Binding(
                            get: { naming.subtitleLanguage },
                            set: { naming.typeSubtitleLanguage($0) }),
                         options: subtitleLanguageOptions,
                         prompt: "XX",
                         help: String(localized: "Language of the SUBTITLES, as an ISDCF code. XX means none; a lower-case code (fr) means burnt-in rather than a subtitle track."))
        disagreementRow(.subtitles)
        // The language field's other two parts, as the shared builder
        // writes them: the subtitle code's case and the caption suffix.
        Toggle(String(localized: "Burned-in subtitles"), isOn: $naming.subtitlesBurnedIn)
            .disabled(!naming.canBurnInSubtitles)
            .help(String(localized: "On, the subtitle code is written in lower case (EN-fr): by the convention, subtitles burned into the picture rather than carried as a subtitle track."))
        Picker(selection: $naming.captions) {
            ForEach(ISDCFNameModel.captionChoices, id: \.self) { code in
                if code.isEmpty {
                    Text("None").tag(code)
                } else {
                    Text(verbatim: code).tag(code)
                }
            }
        } label: {
            FieldLabel(String(localized: "Captions"),
                       help: String(localized: "Closes the language field: CCAP for closed captions, OCAP or OPNCAP for open captions. None leaves it off."))
        }
    }

    @ViewBuilder
    private var territoryRows: some View {
        NamingComboField(title: String(localized: "Territory"),
                         value: $naming.territory,
                         options: DCPReleaseTerritory.nameOptions,
                         prompt: "INT",
                         help: String(localized: "The territory this release is for, as an ISDCF code — BE, FR, INT for international. It drives the CPL's ReleaseTerritory too, as its region code: 001 for INT."),
                         normalize: DCPReleaseTerritory.nameInput)
        disagreementRow(.territory)
        if let cpl = DCPReleaseTerritory.cplCode(fromName: naming.territory) {
            Text("In the name: \(naming.territory.trimmingCharacters(in: .whitespaces)). In the CPL, unless the Metadata tab states another: \(cpl).")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        NamingTextField(title: String(localized: "Rating (optional)"), text: $naming.rating,
                      placeholder: "12",
                      help: String(localized: "The certificate for this territory, as the local agency writes it — 12, PG-13. Left empty the field is dropped from the name."))
    }

    @ViewBuilder
    private var audioRows: some View {
        NamingComboField(title: String(localized: "Audio config"),
                         value: $naming.audioConfig,
                         options: ISDCFNameBuilder.audioConfigs,
                         prompt: "51",
                         help: String(localized: "How the sound is laid out: 10 mono, 20 stereo, 51 for 5.1, 71 for 7.1. It has to match the channels actually in the sound track file."))
        disagreementRow(.audio)
    }

    @ViewBuilder
    private var resolutionRows: some View {
        NamingComboField(title: String(localized: "Resolution"),
                         value: $naming.resolution,
                         options: ISDCFNameBuilder.resolutions.map { ($0, "") },
                         prompt: "2K",
                         help: String(localized: "Picture resolution: 2K, 4K. What the essence really is, not what it was mastered from."))
        disagreementRow(.resolution)
    }

    /// A field's preset actions.
    private func presetActions(_ list: NamingPresetList) -> NamingPresetActions {
        NamingPresetActions(list: list, presets: presets.presets(list), readOnly: presets.isReadOnly,
                            request: { presetRequest = $0 })
    }

    @ViewBuilder
    private var studioFacilityRows: some View {
        NamingComboField(title: String(localized: "Studio"), value: $naming.studio, options: [],
                         prompt: "CBT",
                         help: String(localized: "Three- or four-letter code for the studio or distributor releasing the film."),
                         presets: presetActions(.studio))
        disagreementRow(.studio)
        if let distributor = presetFill.distributor {
            presetNotice(String(localized: "Use also sets the CPL's Distributor to “\(distributor)”."))
        }
        NamingComboField(title: String(localized: "Facility"), value: $naming.facility, options: [],
                         prompt: "CBT",
                         help: String(localized: "Three- or four-letter code for the house that mastered this package — yours."),
                         presets: presetActions(.facility))
        disagreementRow(.facility)
        if let facility = presetFill.facility {
            presetNotice(String(localized: "Use also sets the CPL's Facility to “\(facility)”."))
        }
        if presets.isReadOnly {
            Text(presets.statusText)
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    private func presetNotice(_ text: String) -> some View {
        Label(text, systemImage: "arrow.turn.down.right")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Under the name when it is an existing title: the date changes only
    /// when asked, and the whole name is rebuilt only when asked.
    private var nameChoices: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 16) {
                if let date = original.flatMap(NamingUse.dateToken), date != ExportNameCheck.today() {
                    Toggle(String(localized: "Date it today"), isOn: $datedToday)
                        .help(String(localized: "Replace the date in this name with today's. Unticked, the name keeps the date it has."))
                }
                Toggle(String(localized: "Rebuild Name"), isOn: $rebuild)
                    .help(String(localized: "Write the whole name from these fields — today's date, the title as the convention shortens it, the modifiers in the convention's order — instead of changing only the fields you changed."))
                Spacer()
            }
            .toggleStyle(.checkbox)
            // Why Use waits: the field whose change does not fit this name.
            if case .cannotEdit(_, let failure) = outcome {
                Label([failure.explanation,
                       String(localized: "Tick Rebuild Name to write the whole name from the fields instead.")]
                        .joined(separator: " "),
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .controlSize(.small)
    }

    @ViewBuilder
    private var standardRows: some View {
        LabeledContent(String(localized: "Standard")) {
            Text(standard == .interop ? "InterOp" : "SMPTE")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var packageRows: some View {
        LabeledContent(String(localized: "Package")) {
            PackageTypeSwitch(selection: $naming.packageType,
                              allowsVersionFile: allowsVersionFile)
        }
        .onAppear { if !allowsVersionFile { naming.packageType = "OV" } }
        disagreementRow(.packageType)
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

    /// Opened from a name: the name is written back where it came from, in
    /// one undo step. Copy is still there for the delivery form.
    @ViewBuilder
    private func useButtons(_ purpose: NamingSheetPurpose) -> some View {
        Button(String(localized: "Cancel")) {
            onCancel()
            dismiss()
        }
        .keyboardShortcut(.cancelAction)
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(shownName, forType: .string)
        } label: {
            Label(String(localized: "Copy"), systemImage: "doc.on.doc")
        }
        .help(String(localized: "Copy the generated name to the clipboard."))
        Button {
            guard let name = outcome.name else { return }
            onUse(name)
            dismiss()
        } label: {
            Label(purpose.useLabel, systemImage: "checkmark")
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
        .disabled(outcome.name == nil)
        .help(purpose.useHelp)
    }

    /// The Export window's helper: the name is pasted into a delivery form or
    /// an email next.
    private var copyAndCloseButton: some View {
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

    // MARK: Colored segmented preview

    /// EasyDCP-ish per-field palette, cycled if the field count ever grows.
    private static let segmentColors: [Color] = [
        .red, .cyan, .green, .blue, .orange, .purple,
        .orange, .mint, .green, .red, .blue, .yellow,
    ]

    /// Twice the size the name was drawn at (13 pt), in the same face.
    static let nameFontSize: CGFloat = 26

    /// The whole name, each field's token in its colour with the field's
    /// name under it, wrapping between fields — after an underscore, never
    /// inside a token. Each token can be selected; Copy takes the whole name.
    private var namePreview: some View {
        let segments = shownSegments
        let name = shownName
        return VStack(alignment: .leading, spacing: 4) {
            if let notice = outcomeNotice {
                Text(notice)
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ISDCFFlowLayout(spacing: 0, rowSpacing: 8) {
                ForEach(Array(segments.enumerated()), id: \.offset) { i, seg in
                    VStack(alignment: .leading, spacing: 1) {
                        // Not fixed in size: a single token wider than the
                        // panel (a long modifier) is truncated in the middle
                        // rather than drawn past its edge.
                        (Text(verbatim: seg.token)
                            .foregroundColor(Self.color(of: seg.field))
                         + Text(verbatim: i < segments.count - 1 ? "_" : "")
                            .foregroundColor(.secondary))
                            .font(.system(size: Self.nameFontSize, weight: .bold, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        // Padded, so a field's name wider than its token
                        // stays apart from the next one's.
                        Text(seg.field.map(labelFor) ?? "")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.trailing, 8)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(name)
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                // The whole name as one text, to select all or part of it.
                Text(verbatim: name)
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("\(name.count) characters")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }

    /// The tokens drawn: the builder's segments for a built name, the
    /// title's own fields for an edited one.
    private var shownSegments: [(token: String, field: ISDCFNameBuilder.ISDCFField?)] {
        if case .built = outcome {
            return naming.builder(standard: standard, packageType: packageType,
                                  fallbackTitle: fallbackTitle).builtSegments().map { ($0.value, $0.field) }
        }
        return ExportNameCheck.labelledFields(of: shownName)
    }

    /// Each field's colour, the same wherever it stands; a field the
    /// convention does not place is grey.
    private static func color(of field: ISDCFNameBuilder.ISDCFField?) -> Color {
        guard let field, let index = ISDCFNameBuilder.ISDCFField.allCases.firstIndex(of: field) else {
            return .secondary
        }
        return segmentColors[index % segmentColors.count]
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

    /// A subview's own size, but never wider than the row: one wider than
    /// that is offered the row's width, and truncates.
    static func size(of sub: LayoutSubview, within width: CGFloat) -> CGSize {
        let ideal = sub.sizeThatFits(.unspecified)
        guard width.isFinite, ideal.width > width else { return ideal }
        return sub.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, usedWidth: CGFloat = 0
        for sub in subviews {
            let size = Self.size(of: sub, within: maxWidth)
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
            let size = Self.size(of: sub, within: bounds.width)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + rowSpacing
                rowHeight = 0
            }
            sub.place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                      proposal: ProposedViewSize(width: size.width, height: size.height))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
