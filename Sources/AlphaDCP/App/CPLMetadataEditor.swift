import SwiftUI
import AlphaDCPKit
import AlphaSubDCPNaming
import AlphaSubDCPRead
import AlphaSubUI

// MARK: - CPL metadata editor
//
// A grouped Form bound field-by-field to `store.project.cplMetadata`
// (SMPTE ST 429-7 + 429-16). The binding semantic that matters is RDD 52
// §8.6.1: an unknown value is signalled by the *absence* of the optional
// element, never by an empty one. Every optional field below therefore has an
// explicit "not specified" state that maps to `nil`, and a text field whose
// draft is empty (or whitespace) commits `nil` — an empty string is never
// written into the model.
//
// Mutation discipline: the store has no CPL-metadata mutator
// yet, so the editor performs `model.markDirty(); store.snapshotForUndo()`
// itself and then hands the actual change to `mutateMetadata`, which the
// orchestrator wires to a store method (see the file footer note). Undo
// granularity is one snapshot per *committed* edit — text fields hold a
// local draft and commit on Return or focus loss, so typing does not spam
// the undo stack.

struct CPLMetadataEditor: View {

    let store: DCPProjectStore
    @ObservedObject var model: AlphaDCPModel

    /// Applies a change to `store.project.cplMetadata`. Wired by the
    /// orchestrator to a `DCPProjectStore` mutator; the editor itself has
    /// already done `markDirty()` + `snapshotForUndo()` before calling it.
    /// The default is a no-op so the view compiles standalone — a real
    /// wiring is required for edits to land.
    var mutateMetadata: (@escaping (inout DCPCPLMetadata) -> Void) -> Void = { _ in }

    // MARK: Store access

    /// The composition whose CPL these fields describe: the one selected in
    /// the outline, or the first when nothing is.
    ///
    /// Everything on this tab is stated per composition playlist — ST 429-7
    /// puts ContentKind, ContentVersion and the RatingList in the CPL, and
    /// ST 429-16 puts the metadata asset in that CPL's first reel. A project
    /// of two CPLs therefore has two of each, and the editor follows the
    /// selection instead of showing one set as if it were the package's.
    private var composition: DCPComposition? {
        model.selectedComposition ?? store.project.compositions.first
    }

    private var metadata: DCPCPLMetadata { store.project.cplMetadata(for: composition?.uuid) }

    /// Stored and active areas as this CPL will be written with them.
    private var areas: DCPExportPlanner.ResolvedPictureAreas {
        DCPExportPlanner.resolvedPictureAreas(metadata: metadata, composition: composition,
                                              fallbackAspectField: model.namingAspectField)
    }

    /// The standard incantation: redraw + one undo snapshot per committed
    /// edit, then the mutation itself.
    private func edit(_ change: @escaping (inout DCPCPLMetadata) -> Void) {
        model.markDirty()
        store.snapshotForUndo()
        mutateMetadata(change)
    }

    private func binding<T: Equatable>(
        _ keyPath: WritableKeyPath<DCPCPLMetadata, T>
    ) -> Binding<T> {
        Binding(get: { metadata[keyPath: keyPath] },
                set: { newValue in edit { $0[keyPath: keyPath] = newValue } })
    }

    // MARK: - Body

    var body: some View {
        Form {
            if store.project.compositions.count > 1 { compositionSection }
            identitySection
            originSection
            technicalSection
            languagesSection
        }
        .formStyle(.grouped)
    }

    // MARK: Identity

    /// ST 429-7 ContentKind values (2006 + Amendment 1). `feature` drives the
    /// RDD 52 §8.5 FFEC/FFMC marker rule.
    private static let contentKinds: [(value: String, label: String)] = [
        ("feature", "Feature"),
        ("trailer", "Trailer"),
        ("teaser", "Teaser"),
        ("short", "Short"),
        ("advertisement", "Advertisement"),
        // "psa" is the value ST 429-7 Table 2 defines. This listed
        // "public-service-announcement", which is in no scope and fails a
        // validator's ContentKind check.
        ("psa", "Public service announcement"),
        ("policy", "Policy"),
        ("rating", "Rating"),
        ("transitional", "Transitional"),
        ("episode", "Episode"),
        ("clip", "Clip"),
        ("highlights", "Highlights"),
        ("promo", "Promo"),
        ("stereocard", "Stereo card"),
        ("event", "Event"),
        ("test", "Test"),
        ("other", "Other"),
    ]

    /// Which CPL is being described — shown only when there is more than one,
    /// which is the only time the question exists.
    private var compositionSection: some View {
        Section {
            LabeledContent("Composition") {
                Text(verbatim: composition?.title ?? "")
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
            }
            Text("Each composition playlist carries its own metadata (SMPTE ST 429-7 and ST 429-16). Select another CPL in the outline to edit its own.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var identitySection: some View {
        Section("CPL identity") {
            // Named for the element each one writes. They were "Content title"
            // and "Annotation", which read as two spellings of one thing — and
            // neither is the CPL's ContentTitleText, which takes the package
            // name. Two different titles under one word is how an operator ends
            // up filling in the field that does not go where they think.
            OmittableTextRow(title: String(localized: "Full content title"),
                             value: metadata.contentTitleText,
                             help: String(localized: "The film's title in plain language, written to the CPL's ST 429-16 FullContentTitleText. It is also used as the package name when the export names none. The CPL's own ContentTitleText is the package (DCNC) name, not this.")) { committed in
                edit { $0.contentTitleText = committed }
            }
            annotationRow
            contentKindRow
            OmittableTextRow(title: String(localized: "Content version label"),
                             value: metadata.contentVersionLabel,
                             help: String(localized: "ContentVersion/LabelText — a human-readable note naming this version of the content, such as VOSTNL or DIRECTORS_CUT. Left empty, the CPL's own name is written."),
                             placeholder: String(localized: "e.g. VOSTNL — defaults to the CPL name")) { committed in
                edit { $0.contentVersionLabel = committed }
            }
            LabeledContent("Version number") {
                HStack(spacing: 6) {
                    Text(verbatim: "\(metadata.versionNumber)")
                        .foregroundStyle(.secondary)
                    Stepper("Version number", value: binding(\.versionNumber), in: 1...999)
                        .labelsHidden()
                }
            }
        }
    }

    /// The CPL's `AnnotationText`, shown but not editable.
    ///
    /// It is not a second name: ClairMeta fails a CPL whose AnnotationText
    /// differs from its ContentTitleText, and easyDCP writes them identical.
    /// Offering it as free text invited a mismatch that only a validator would
    /// catch, and made someone retype a 60-character DCNC name to avoid one.
    private var annotationRow: some View {
        LabeledContent {
            HStack(spacing: 6) {
                // What the CPL's AnnotationText IS: its name. The writer puts
                // the CPL name in both AnnotationText and ContentTitleText, so
                // showing the full content title here (the film's plain title) described
                // an element that says the package name.
                Text(verbatim: composition?.title ?? "")
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Image(systemName: "lock")
                    .foregroundStyle(.tertiary)
            }
        } label: {
            FieldLabel(String(localized: "Annotation"),
                       help: String(localized: "The CPL's AnnotationText has to match its content title — validators fail a package where the two differ, so it follows the title automatically."))
        }
    }

    private var contentKindRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker("Content kind", selection: binding(\.contentKind)) {
                ForEach(kindsIncludingCurrent(metadata.contentKind), id: \.value) { kind in
                    Text(LocalizedStringKey(kind.label)).tag(kind.value)
                }
            }
            if metadata.contentKind.lowercased() == "feature" {
                Label("\"feature\" requires FFEC + FFMC markers (RDD 52 §8.5 / Bv2.1).",
                      systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The picker must never lose a value it doesn't know (e.g. imported from
    /// a foreign CPL) — offer it verbatim alongside the standard kinds.
    private func kindsIncludingCurrent(_ current: String) -> [(value: String, label: String)] {
        if Self.contentKinds.contains(where: { $0.value == current }) {
            return Self.contentKinds
        }
        return Self.contentKinds + [(current, String(localized: "\(current) (custom)"))]
    }

    // MARK: Origin

    private var originSection: some View {
        Section("Origin") {
            // NOTE: the §8 spec lists `issuer`, but DCPCPLMetadata has no such
            // field yet — omitted here rather than invented.
            OmittableTextRow(title: String(localized: "Chain"), value: metadata.chain,
                               help: String(localized: "ST 429-16 Chain — the distribution chain this package was cut for, e.g. \"theatre\". Rarely changed.")) { committed in
                edit { $0.chain = committed }
            }
            OmittableTextRow(title: String(localized: "Distributor"), value: metadata.distributor,
                               help: String(localized: "ST 429-16 Distributor — who is releasing the film. easyDCP expects it; when it is empty the facility is written in its place.")) { committed in
                edit { $0.distributor = committed }
            }
            OmittableTextRow(title: String(localized: "Facility"), value: metadata.facility,
                               help: String(localized: "ST 429-16 Facility — the house that mastered the package. Yours, not the distributor's.")) { committed in
                edit { $0.facility = committed }
            }
            OmittableTextRow(title: String(localized: "Release territory"),
                             value: metadata.releaseTerritory,
                               help: String(localized: "ST 429-16 ReleaseTerritory — the territory this release is for, as an ISDCF territory code (BE, FR, INT).")) { committed in
                edit { $0.releaseTerritory = committed }
            }
            ratingsRows
            Button {
                let defaults = DCPMetadataDefaults.load()
                edit { $0 = defaults.fillingEmptyFields(of: $0) }
            } label: {
                Label("Fill Empty Fields from Defaults", systemImage: "wand.and.stars")
            }
            .buttonStyle(.borderless)
            .font(.callout)
            .help(String(localized: "Fills the fields left empty here with the values set in Settings ▸ Metadata. A field that already says something is never replaced."))
        }
    }

    /// Editable list of agency/rating pairs. An empty list means the
    /// RatingList carries no entries — omission by emptiness, same rule.
    private var ratingsRows: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(metadata.ratings.indices, id: \.self) { index in
                ratingRow(index)
            }
            Button {
                edit { $0.ratings.append(.init(agency: "", rating: "")) }
            } label: {
                Label("Add Rating", systemImage: "plus")
            }
            .buttonStyle(.borderless)
            .font(.callout)
        }
    }

    private func ratingRow(_ index: Int) -> some View {
        HStack(spacing: 6) {
            CommitTextField(placeholder: String(localized: "Agency"),
                            text: index < metadata.ratings.count
                                ? metadata.ratings[index].agency : "") { committed in
                edit { store in
                    guard index < store.ratings.count else { return }
                    store.ratings[index].agency = committed
                }
            }
            CommitTextField(placeholder: String(localized: "Rating"),
                            text: index < metadata.ratings.count
                                ? metadata.ratings[index].rating : "") { committed in
                edit { store in
                    guard index < store.ratings.count else { return }
                    store.ratings[index].rating = committed
                }
            }
            Button {
                edit { store in
                    guard index < store.ratings.count else { return }
                    store.ratings.remove(at: index)
                }
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .help(String(localized: "Remove this rating"))
        }
    }

    // MARK: Technical

    /// BS.2094 / ST 429-2 sound configurations, mirroring
    /// `DCPPackageWriter.CompositionMetadata.soundConfig(channels:)`.
    private static let soundConfigurations: [(value: String, label: String)] = [
        ("10/C", "1.0 Mono (C)"),
        ("20/L,R", "2.0 Stereo (L, R)"),
        ("51/L,R,C,LFE,Ls,Rs", "5.1 Surround"),
        ("71/L,R,C,LFE,Lss,Rss,Lrs,Rrs", "7.1 Surround"),
    ]

    private var technicalSection: some View {
        Section("Technical") {
            soundConfigurationRow
            soundChannelAssignmentRow
            // Required by ST 429-16 (MainSoundSampleRate, the two picture
            // areas) or always written (Luminance): these four cannot be left
            // out of a CPL, so they are never "not specified". They used to be
            // shown unticked while the export wrote 48000, 14 fL and the raster
            // anyway — an empty box for a value that was in the package.
            RequiredNumberRow(title: String(localized: "Sound sample rate (Hz)"),
                              value: Double(metadata.mainSoundSampleRateHz ?? 48000),
                              allowsDecimals: false,
                              help: String(localized: "ST 429-16 MainSoundSampleRate. A DCP sound track file is 48000; 96000 exists and is rare.")) { committed in
                edit { $0.mainSoundSampleRateHz = Int(committed) }
            }
            pictureAreaRows
            RequiredNumberRow(title: String(localized: "Luminance (foot-lamberts)"),
                              value: metadata.luminanceFootLamberts ?? 14,
                              allowsDecimals: true,
                              help: String(localized: "ST 429-16 Luminance — the screen luminance the grade was made for. 14 fL is the theatrical reference; a projectionist checks this number.")) { committed in
                edit { $0.luminanceFootLamberts = committed }
            }
        }
    }

    /// What the sound MXF declares in ChannelAssignment.
    ///
    /// A different field from "Sound configuration" above, and the difference
    /// matters: that one is the CPL's `MainSoundConfiguration` string, this one
    /// is a byte inside the sound track file. ClairMeta's channel-assignment
    /// check reads THIS, which is why an operator who saw its error and came
    /// looking here found nothing that could fix it.
    @ViewBuilder
    private var soundChannelAssignmentRow: some View {
        // Bv2.1 mandates Configuration 4 outright (RDD 52 §10.3.1), so there
        // is nothing to choose and offering a choice would be a lie.
        if store.project.profile.requiresMCALabelling {
            LabeledContent("Channel assignment") {
                Text(verbatim: DCPSoundChannelAssignment.wildTrack.label)
            }
            Text("Required by SMPTE RDD 52 for this profile.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            Picker("Channel assignment", selection: Binding(
                // The effective value, not the stored one: a project that has
                // made no choice writes the profile's default, and a picker
                // showing "Automatic" while the MXF says Wild Track is how an
                // operator ends up debugging the wrong field.
                get: { store.project.effectiveSoundChannelAssignment },
                set: { newValue in
                    model.markDirty()
                    store.snapshotForUndo()
                    store.updatePackaging { $0.soundChannelAssignment = newValue }
                })) {
                ForEach(DCPSoundChannelAssignment.allCases, id: \.self) { choice in
                    Text(verbatim: choice.label(interop: store.project.profile.standard == .interop)).tag(choice)
                }
            }
            if store.project.profile.standard == .interop {
                Text("InterOp sound files carry no channel assignment by default: the configurations are SMPTE ST 429-2 labels. Choose Wild Track Format only if a lab asks for it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Wild Track Format (Configuration 4) is the default without MCA labels — it is what DaVinci Resolve and easyDCP write, and what ClairMeta expects. Automatic writes the layout's own SMPTE ST 429-2 configuration, which is the right answer once the sound track file carries MCA labels.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// When the project has an audio routing, it is the source of truth for
    /// MainSoundConfiguration (RDD 52 §10.3.1 makes the layout a project
    /// invariant), so the hand-picked picker is replaced by the
    /// routing-generated value and a pointer to where it is edited. The
    /// export planner applies the same precedence, so what is shown here is
    /// what lands in the CPL.
    @ViewBuilder
    private var soundConfigurationRow: some View {
        if let routing = store.project.audioRouting {
            LabeledContent("Sound configuration") {
                Text(verbatim: routing.mainSoundConfiguration(for: store.project.profile))
            }
            Text("Set by the audio routing — edit it in the Import Audio sheet.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            Picker("Sound configuration", selection: binding(\.mainSoundConfiguration)) {
                Text("Not specified").tag(String?.none)
                ForEach(soundConfigOptions, id: \.value) { config in
                    Text(LocalizedStringKey(config.label)).tag(String?.some(config.value))
                }
            }
        }
    }

    private var soundConfigOptions: [(value: String, label: String)] {
        guard let current = metadata.mainSoundConfiguration,
              !current.isEmpty,
              !Self.soundConfigurations.contains(where: { $0.value == current })
        else { return Self.soundConfigurations }
        return Self.soundConfigurations + [(current, String(localized: "\(current) (custom)"))]
    }

    /// Stored and active picture area, shown as the CPL will state them.
    ///
    /// The active area follows the DCNC aspect field of the CPL's name until
    /// someone types their own: `F-137` in a 1998×1080 raster is 1480×1080,
    /// and renaming the CPL moves it. A typed value stays, and the name's
    /// answer is offered back beside it.
    private var pictureAreaRows: some View {
        let areas = self.areas
        let stored = areas.stored
        let active = areas.active
        let storedHelp = String(localized: "ST 429-16 MainPictureStoredArea — the coded raster of the picture essence, e.g. 2048×858. Filled from the package when it declares one.")
        let activeHelp = String(localized: "ST 429-16 MainPictureActiveArea — the rectangle a projector maps, which may be smaller than the stored raster when the master is letterboxed. Subtitle positions are measured against this.")
        return VStack(alignment: .leading, spacing: 6) {
            RequiredNumberRow(title: String(localized: "Stored width"),
                              value: stored.map { Double($0.width) },
                              allowsDecimals: false, help: storedHelp) { committed in
                edit {
                    $0.mainPictureStoredWidth = Int(committed)
                    $0.mainPictureStoredHeight = $0.mainPictureStoredHeight ?? stored?.height
                }
            }
            RequiredNumberRow(title: String(localized: "Stored height"),
                              value: stored.map { Double($0.height) },
                              allowsDecimals: false, help: storedHelp) { committed in
                edit {
                    $0.mainPictureStoredHeight = Int(committed)
                    $0.mainPictureStoredWidth = $0.mainPictureStoredWidth ?? stored?.width
                }
            }
            RequiredNumberRow(title: String(localized: "Active width"),
                              value: active.map { Double($0.width) },
                              allowsDecimals: false, help: activeHelp) { committed in
                edit {
                    // Typing one number states the rectangle: the other keeps
                    // what was on screen, and the name stops deciding.
                    $0.mainPictureActiveWidth = Int(committed)
                    $0.mainPictureActiveHeight = active?.height ?? $0.mainPictureActiveHeight
                    $0.mainPictureActiveAreaIsManual = true
                }
            }
            RequiredNumberRow(title: String(localized: "Active height"),
                              value: active.map { Double($0.height) },
                              allowsDecimals: false, help: activeHelp) { committed in
                edit {
                    $0.mainPictureActiveHeight = Int(committed)
                    $0.mainPictureActiveWidth = active?.width ?? $0.mainPictureActiveWidth
                    $0.mainPictureActiveAreaIsManual = true
                }
            }
            activeAreaOriginNote(areas)
        }
    }

    /// Says where the active area came from, and offers the name's answer back
    /// when someone's own numbers stand in its place.
    @ViewBuilder
    private func activeAreaOriginNote(_ areas: DCPExportPlanner.ResolvedPictureAreas) -> some View {
        switch areas.activeOrigin {
        case .name(let field):
            Label("Active area from the name: \(field)", systemImage: "textformat")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .stated:
            if let fromName = areas.activeFromName, let field = areas.nameAspectField,
               fromName != areas.active {
                let size = "\(fromName.width) × \(fromName.height)"
                Button {
                    edit {
                        $0.mainPictureActiveWidth = nil
                        $0.mainPictureActiveHeight = nil
                        $0.mainPictureActiveAreaIsManual = false
                    }
                } label: {
                    Label("Use the name's \(field): \(size)", systemImage: "arrow.uturn.backward")
                }
                .buttonStyle(.borderless)
                .font(.callout)
                .help(String(localized: "The active area was typed in, or declared by the imported CPL. This replaces it with the area the name's aspect field implies, and lets it follow the name from then on."))
            }
        case .storedRaster:
            if areas.stored != nil {
                Text("The name states no image ratio (F-185, S-239, F-137…), so the active area is the stored raster.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("No picture on the first reel yet — the areas are filled in when there is one, or from the name's aspect field.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Languages

    private var languagesSection: some View {
        Section("Languages") {
            LanguageTokenField(title: "Main subtitle languages",
                               languages: metadata.mainSubtitleLanguages) { committed in
                edit { $0.mainSubtitleLanguages = committed }
            }
            LanguageTokenField(title: "Additional subtitle languages",
                               languages: metadata.additionalSubtitleLanguages) { committed in
                edit { $0.additionalSubtitleLanguages = committed }
            }
        }
    }
}

// MARK: - Omittable text row

/// A `LabeledContent` text row with RDD 52 §8.6.1 omission semantics: the
/// model value is `nil` ("not specified") until the user commits non-empty
/// text, and committing an empty or whitespace-only draft writes `nil`, never
/// `""`. The draft is local; it commits on Return or focus loss, so the undo
/// stack sees one snapshot per committed edit.
private struct OmittableTextRow: View {
    let title: String
    let value: String?
    /// Shown on hover over the field name. Nil for a field whose name is the
    /// whole explanation.
    var help: String? = nil
    /// What an empty field suggests. "Not specified" is the honest default;
    /// a field with a convention worth following says so instead.
    var placeholder: String = String(localized: "Not specified")
    let onCommit: (String?) -> Void

    var body: some View {
        LabeledContent {
            CommitTextField(placeholder: placeholder,
                            text: value ?? "") { committed in
                let trimmed = committed.trimmingCharacters(in: .whitespaces)
                let newValue: String? = trimmed.isEmpty ? nil : trimmed
                if newValue != value { onCommit(newValue) }
            }
        } label: {
            FieldLabel(title, help: help)
        }
    }
}

/// A plain text field that edits a local draft and commits on Return or
/// focus loss. Re-syncs from the model when the value changes externally
/// (e.g. undo) while the field is not focused.
private struct CommitTextField: View {
    let placeholder: String
    let text: String
    let onCommit: (String) -> Void

    @State private var draft: String
    @FocusState private var focused: Bool

    init(placeholder: String, text: String, onCommit: @escaping (String) -> Void) {
        self.placeholder = placeholder
        self.text = text
        self.onCommit = onCommit
        _draft = State(initialValue: text)
    }

    var body: some View {
        TextField(placeholder, text: $draft, prompt: Text(placeholder))
            .labelsHidden()
            .focused($focused)
            .onSubmit(commitIfChanged)
            .onChange(of: focused) { _, isFocused in
                if !isFocused { commitIfChanged() }
            }
            .onChange(of: text) { _, newText in
                if !focused { draft = newText }
            }
    }

    private func commitIfChanged() {
        if draft != text { onCommit(draft) }
    }
}

// MARK: - Required number row

/// A number row for an element the CPL always carries. The box is ticked and
/// cannot be cleared — it says "this is written", which is the truth — and the
/// field commits parsed numbers on Return or focus loss. A draft that is not a
/// number goes back to the current value, so a partial edit never writes
/// garbage. `value` is nil only while there is nothing to state yet (a project
/// with no picture has no raster), and the field is then empty and inert.
private struct RequiredNumberRow: View {
    let title: String
    let value: Double?
    let allowsDecimals: Bool
    var help: String? = nil
    let onCommit: (Double) -> Void

    @State private var draft: String = ""
    @FocusState private var focused: Bool

    var body: some View {
        LabeledContent {
            HStack(spacing: 6) {
                Toggle("Specified", isOn: .constant(value != nil))
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .disabled(true)
                    .help(String(localized: "Always written: SMPTE ST 429-16 requires this element in the composition metadata."))
                TextField(title, text: $draft, prompt: Text("Not available yet"))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(minWidth: 70)
                    .disabled(value == nil)
                    .focused($focused)
                    .onSubmit(commitDraft)
                    .onChange(of: focused) { _, isFocused in
                        if !isFocused { commitDraft() }
                    }
                    .onChange(of: value) { _, newValue in
                        if !focused { draft = Self.format(newValue, allowsDecimals: allowsDecimals) }
                    }
                    .onAppear {
                        draft = Self.format(value, allowsDecimals: allowsDecimals)
                    }
            }
        } label: {
            FieldLabel(title, help: help)
        }
    }

    private func commitDraft() {
        guard let value else { return }
        let trimmed = draft.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
        guard let parsed = Double(trimmed), parsed > 0,
              allowsDecimals || parsed == parsed.rounded() else {
            // Revert an unparseable draft rather than writing it.
            draft = Self.format(value, allowsDecimals: allowsDecimals)
            return
        }
        if parsed != value { onCommit(parsed) }
    }

    private static func format(_ value: Double?, allowsDecimals: Bool) -> String {
        guard let value else { return "" }
        return allowsDecimals ? String(format: "%g", value) : "\(Int(value))"
    }
}

// MARK: - Language token field

/// A token field over BCP-47 language tags, fed by `ISDCFLanguageTable`
/// (AlphaSubDCPNaming). An empty token list is the "not specified" state —
/// the writer omits the element. Tags are stored as BCP-47, matching the
/// 429-16 `MainSubtitleLanguageList` convention.
private struct LanguageTokenField: View {
    let title: String
    let languages: [String]
    let onCommit: ([String]) -> Void

    var body: some View {
        LabeledContent(LocalizedStringKey(title)) {
            VStack(alignment: .trailing, spacing: 6) {
                if languages.isEmpty {
                    Text("Not specified")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                } else {
                    TokenFlowLayout(spacing: 4) {
                        ForEach(languages, id: \.self) { tag in
                            token(tag)
                        }
                    }
                    .frame(maxWidth: 260, alignment: .trailing)
                }
                addMenu
            }
        }
    }

    private func token(_ tag: String) -> some View {
        HStack(spacing: 4) {
            Text(displayName(for: tag))
                .font(.caption)
                .lineLimit(1)
            Button {
                onCommit(languages.filter { $0 != tag })
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption2)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(String(localized: "Remove this language"))
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(.quaternary, in: Capsule())
    }

    private var addMenu: some View {
        Menu {
            ForEach(addableEntries, id: \.rfc5646Tag) { entry in
                Button("\(entry.dcncLanguage) (\(entry.rfc5646Tag))") {
                    onCommit(languages + [entry.rfc5646Tag])
                }
            }
        } label: {
            Label("Add Language", systemImage: "plus")
                .font(.callout)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    /// Text-capable registry entries not already in the list.
    private var addableEntries: [ISDCFLanguageEntry] {
        ISDCFLanguageTable.allTextLanguages
            .filter { !languages.contains($0.rfc5646Tag) }
    }

    private func displayName(for tag: String) -> String {
        guard let entry = ISDCFLanguageTable.entry(forBCP47: tag) else { return tag }
        return "\(entry.dcncLanguage) (\(tag))"
    }
}

// MARK: - Flow layout for tokens

/// Minimal wrapping layout (macOS 13 `Layout` protocol) so language tokens
/// flow left-to-right and wrap instead of clipping.
private struct TokenFlowLayout: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize,
                      subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize,
                       subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
