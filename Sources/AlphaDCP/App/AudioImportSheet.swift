import SwiftUI
import UniformTypeIdentifiers

/// MXF has no system UTI on macOS, so it has to be declared to appear in an
/// open panel at all. Without this a sound MXF is greyed out and the only way
/// to route an existing DCP's audio is to find loose WAVs that may not exist.
enum DCPAudioFileTypes {
    static let mxf = UTType(filenameExtension: "mxf") ?? .data
}
import AppKit
import AlphaSubDCPWrite
import AlphaSubDCPNaming
import AlphaDCPKit

// MARK: - Audio import sheet (easyDCP-style channel routing)
//
// The sheet is dumb. It edits the `DCPAudioRouting` binding, shows the
// model's `validate(for:)` violations inline, and hands the chosen files plus
// the final routing to the host through `onImport`. It never touches the
// store or the export path.
//
// EVERY layout question goes through the project's `DCPProfile`. It used to ask
// none of them: the sheet offered the RDD 52 Table 3 container — sixteen slots,
// five optional channels, mandatory MCA labelling, "Bv2.1" written on the
// preset — to a SMPTE 429 or InterOp project that cannot carry any of it. What
// the operator picked there was not what the package would contain.
//
// The host (`AlphaDCPModel` + `AlphaDCPContentView`) wires it so that:
//   - there is ONE routing per project, living in `DCPProject.audioRouting` —
//     RDD 52 §10.3.1 requires the channel layout to stay constant across
//     every reel, and document state is the only place that survives
//     save → reopen;
//   - the CPL's MainSoundConfiguration comes from
//     `routing.mainSoundConfiguration()` (see `DCPExportPlanner`), never a
//     hand-typed string;
//   - `isSilence` slots (and undecided slots) read as zero samples through
//     `routing.effectiveAssignment(forChannel:)`.
//
// The routed audio is written into the package: the export builds the
// container channel by channel from this routing (`containerChannels(for:)`),
// so the essence, the CPL's MainSoundConfiguration and the MCA labels are
// three readings of one description rather than three chances to disagree.
// Sources that are not 48 kHz integer PCM are conformed with ffmpeg first —
// see `RoutedSourcePrep`. For a long time none of that existed and the
// package shipped silence under a CPL describing the routing, which is the
// mismatch this app rejects in other vendors' work.

struct AudioImportSheet: View {

    @Binding var routing: DCPAudioRouting
    /// The package the project is making. Decides the channel map, which
    /// optional channels exist, and whether MCA labelling is available,
    /// required, or impossible.
    let profile: DCPProfile
    /// The file that opened the sheet from a reel's sound slot, the Bin or the
    /// timeline. Named at the top, with how its channels landed: a WAV states
    /// no channel order, so this is the moment to check it.
    var suggestedSource: URL? = nil
    /// True when the sheet is open on a sound source that already exists: the
    /// confirming button then saves it instead of importing another.
    var isEditing: Bool = false
    /// Called with the unique source files (channel order) and the routing.
    let onImport: ([URL], DCPAudioRouting) -> Void
    let onCancel: () -> Void

    @State private var violations: [String] = []

    private let gridColumns: [GridItem] = [
        GridItem(.fixed(150), alignment: .leading),   // channel label
        GridItem(.flexible(minimum: 180), alignment: .leading), // source path
        GridItem(.fixed(52), alignment: .center),     // browse + clear
        GridItem(.fixed(96), alignment: .leading),    // channel-of-source
        GridItem(.fixed(150), alignment: .leading),   // probe readout
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Import Audio")
                .font(.title2)
                .fontWeight(.semibold)

            if let suggestedSource { suggestionBanner(suggestedSource) }

            layoutSection
            configSection
            sourceFilesSection

            if !violations.isEmpty { violationsSection }

            footer
        }
        .padding(20)
        .frame(width: 780, height: suggestedSource == nil ? 700 : 780)
        .onAppear { normalizeForProfile(); revalidate() }
        .onChange(of: routing) { _, _ in revalidate() }
    }

    // MARK: Suggested source

    @ViewBuilder
    private func suggestionBanner(_ url: URL) -> some View {
        let members = DCPAudioRouting.stemSet(containing: url)
        let isSet = members.count > 1
        let paths = isSet ? Set(members.map(\.path)) : [url.path]
        let name = isSet ? stemSetName(url) : url.lastPathComponent
        let fed = slots.filter { slot in
            guard let assignment = routing.assignments[slot.key],
                  let path = assignment.sourcePath else { return false }
            return paths.contains(path) && !assignment.isSilence
        }
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                if fed.isEmpty {
                    Label(String(localized: "The routing already takes audio from other files, so “\(name)” has not been routed. Replace the routing with it, or assign its channels row by row."),
                          systemImage: "info.circle")
                        .fixedSize(horizontal: false, vertical: true)
                    Button(String(localized: "Replace Routing with “\(name)”")) {
                        replaceRouting(with: url)
                    }
                } else {
                    let group = routing.soundfieldGroup.displayName
                    let order = fed.map { slot in
                        "\(channelLabel(slot)) ← \(sourceLabel(routing.assignments[slot.key]))"
                    }.joined(separator: ", ")
                    Label(isSet
                          ? String(localized: "“\(name)” is routed as \(group) by file name: \(order). Check each row before importing.")
                          : String(localized: "“\(name)” is routed as \(group): \(order). A WAV does not say which channel is which — check this order against the mix before importing."),
                          systemImage: "arrow.triangle.branch")
                        .fixedSize(horizontal: false, vertical: true)
                    // More channels in the file than the preset has slots: the
                    // rest are not in the package, and nothing else says so.
                    if let total = fed.compactMap({ routing.assignments[$0.key]?.sourceChannelCount }).first,
                       total > fed.count {
                        let totalText = "\(total)"
                        let routedText = "\(fed.count)"
                        Text(String(localized: "“\(name)” has \(totalText) channels and \(routedText) of them are routed. Choose a preset with room for the rest, or assign them by hand."))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
        }
    }

    /// A stem set over a fresh routing, with whatever it could not place said.
    private func applyStems(_ set: [URL]) {
        let (replaced, unplaced) = routing.adding(stems: set, profile: profile)
        routing = replaced
        if !unplaced.isEmpty {
            let names = unplaced.map(\.lastPathComponent).joined(separator: ", ")
            violations = [String(localized: "Could not place \(names) — assign these manually.")]
                + routing.validate(for: profile)
        }
    }

    /// "…_A01_*.wav" — the set, named by what its stems share.
    private func stemSetName(_ url: URL) -> String {
        let base = url.deletingPathExtension().lastPathComponent
        guard let token = base.split(whereSeparator: { "_.- ".contains($0) }).last else {
            return url.lastPathComponent
        }
        return String(base.dropLast(token.count)) + "*." + url.pathExtension
    }

    /// What feeds a slot, as the banner says it: a stem by the channel its name
    /// carries ("Ls"), a channel of an interleaved file by its number.
    private func sourceLabel(_ assignment: DCPChannelAssignment?) -> String {
        guard let assignment, let path = assignment.sourcePath else { return "—" }
        if assignment.sourceChannelCount == 1 {
            let base = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            return base.split(whereSeparator: { "_.- ".contains($0) }).last.map(String.init) ?? "1"
        }
        return "\(assignment.channelInFile)"
    }

    /// The tag symbol a slot carries ("L", "LFE", "HI") — what a mix engineer
    /// reads a channel order in.
    private func channelLabel(_ slot: DCPAudioRouting.Slot) -> String {
        switch slot.role {
        case .mainGroup(let label), .optionalChannel(let label, _): return label
        case .mandatorySilence, .unusedInGroup: return "\(slot.channel)"
        }
    }

    /// The banner's Replace: the dropped file becomes the whole routing.
    private func replaceRouting(with url: URL) {
        let set = DCPAudioRouting.stemSet(containing: url)
        if set.count > 1 {
            applyStems(set)
            return
        }
        guard let layout = probeSource(url) else {
            violations = [String(localized: "Could not read the channel layout of \(url.lastPathComponent).")]
                + routing.validate(for: profile)
            return
        }
        let replaced = routing.adding(sourceAt: url.path, channelCount: layout.channels,
                                      profile: profile, bitDepth: layout.bits,
                                      sampleRateHz: layout.rate, durationSeconds: layout.seconds)
        guard replaced.takesAudio(fromPath: url.path) else {
            violations = [String(localized: "Could not place \(url.lastPathComponent) — assign these manually.")]
                + routing.validate(for: profile)
            return
        }
        routing = replaced
    }

    // MARK: Layout section

    private var layoutSection: some View {
        GroupBox(String(localized: "Layout — \(profile.displayName)")) {
            VStack(alignment: .leading, spacing: 10) {
                LabeledContent("Preset") {
                    Picker("Preset", selection: $routing.soundfieldGroup) {
                        ForEach(DCPSoundfieldGroup.allCases, id: \.self) { group in
                            Text(verbatim: group.displayName).tag(group)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 220)
                }
                LabeledContent("Audio Channel Format") {
                    Text(verbatim: channelFormatDescription)
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Channels") {
                    Text(verbatim: "\(assignedCount)/\(slots.count)")
                        .foregroundStyle(.secondary)
                }
                // RDD 52 §10.3.2 makes labelling part of what Bv2.1 IS, and an
                // InterOp track file has no framework to label with — a toggle
                // is only honest for the profile in between.
                if profile.allowsMCALabelling && !profile.requiresMCALabelling {
                    Toggle("Use Multi Channel Audio Labeling Framework", isOn: $routing.useMCA)
                }
                LabeledContent("Soundfield Group") {
                    Text(verbatim: routing.soundfieldGroup.rawValue)
                        .foregroundStyle(.secondary)
                }
                if !profile.optionalAudioChannels.isEmpty {
                    LabeledContent("Optional Channels") {
                        optionalChannelsMenu
                    }
                }
                Text(verbatim: layoutNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 4)
        }
    }

    /// The channels of the file this routing describes, as the profile lays
    /// them out — the one place the grid, the counts and the rows agree.
    private var slots: [DCPAudioRouting.Slot] { routing.slots(for: profile) }

    /// What the sound track file will declare, which is a consequence of the
    /// profile and the labelling, not a thing to choose.
    private var channelFormatDescription: String {
        guard profile.allowsMCALabelling else {
            // The file still declares whatever assignment the layout implies —
            // that is what the writer does, and "Not Labeled" is a value no DCP
            // may carry. What it cannot have is MCA labels.
            guard let config = routing.channelAssignmentConfig else {
                return String(localized: "MXF-Interop, no MCA labels")
            }
            return String(localized: "\(config.displayName) — MXF-Interop, no MCA labels")
        }
        if routing.useMCA {
            // Configuration 4 + MCA is RDD 52 §10.3.1; its own footnote 4 says
            // the pairing is not specified in ST 429-2, and easyDCP fails it
            // on a package that does not claim Bv2.1.
            return profile.requiresMCALabelling
                ? String(localized: "Wild Track Format (Configuration 4, MCA labels)")
                : String(localized: "MCA labels (Configuration 6, ST 429-2 Annex A.2.2)")
        }
        guard let config = routing.channelAssignmentConfig else {
            return String(localized: "None — this layout has no ST 429-2 configuration")
        }
        return String(localized: "\(config.displayName) (ST 429-2 Annex A)")
    }

    private var layoutNote: String {
        switch profile {
        case .smpteBv21:
            return String(localized: "RDD 52 §10.3.1 Table 3: a fixed 16-channel container. Channels 9, 10 and 16 and every slot the mix does not use are recorded silent, and the layout stays the same across the whole composition.")
        case .smpte422:
            return String(localized: "SMPTE ST 429-2 Annex A: the soundfield group fills channels 1 upwards and the optional channels follow it. No 16-channel container, and no Table 3 reserved slots — those are RDD 52 rules. MCA labelling is optional here, and a labelled file declares Configuration 6 (Annex A.2.2), not RDD 52's Configuration 4.")
        case .interop:
            return String(localized: "InterOp: the soundfield group fills channels 1 upwards, with HI and VI-N after it. ST 377-4 MCA labelling is a SMPTE framework, so an InterOp sound track file carries none — the channel order is the only thing that identifies a channel.")
        }
    }

    private var optionalChannelsMenu: some View {
        Menu {
            ForEach(profile.optionalAudioChannels, id: \.channel) { opt in
                Toggle(isOn: optionalChannelBinding(opt.channel)) {
                    Text(verbatim: opt.name)
                }
            }
        } label: {
            Text(verbatim: optionalChannelsSummary)
        }
    }

    private var optionalChannelsSummary: String {
        let enabled = profile.optionalAudioChannels
            .filter { routing.optionalChannels.contains($0.channel) }
        return enabled.isEmpty ? String(localized: "None")
            : enabled.map(\.name).joined(separator: ", ")
    }

    private func optionalChannelBinding(_ channel: Int) -> Binding<Bool> {
        Binding(
            get: { routing.optionalChannels.contains(channel) },
            set: { enabled in
                if enabled { routing.optionalChannels.insert(channel) }
                else {
                    routing.optionalChannels.remove(channel)
                    routing.assignments.removeValue(forKey: channel)
                }
            }
        )
    }

    // MARK: Config section

    private var configSection: some View {
        GroupBox("Config") {
            HStack(spacing: 32) {
                LabeledContent("Sampling Rate") {
                    Text(verbatim: String(format: "%.1f kHz", Double(routing.sampleRateHz) / 1000))
                        .foregroundStyle(routing.sampleRateHz == 48000 ? Color.secondary : Color.red)
                }
                LabeledContent("Duration") {
                    Text(verbatim: routingDuration)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.vertical, 4)
        }
    }

    private var routingDuration: String {
        let seconds = routing.assignments.values
            .compactMap(\.sourceDurationSeconds).max() ?? 0
        guard seconds > 0 else { return "—" }
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }

    // MARK: Source Files section

    private var sourceFilesSection: some View {
        GroupBox("Source Files") {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(verbatim: profile.audioChannelMap == .table3
                         ? String(localized: "Undecided slots are recorded as silence (RDD 52 §10.3.1).")
                         : String(localized: "Undecided channels are recorded as silence."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Auto-Assign Files…", action: autoAssignFromPanel)
                    // Nothing to fill on a sequential layout: it has no
                    // reserved slots, because it has no slots the mix is not
                    // using.
                    if profile.audioChannelMap == .table3 {
                        Button("Silence Fill 9/10/16") {
                            routing.silenceFillReservedChannels()
                        }
                    }
                }
                Text(verbatim: savedWithProjectNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 4) {
                        ForEach(slots, id: \.channel) { slot in
                            routingRow(slot)
                        }
                    }
                }
                .frame(maxHeight: 300)
            }
            .padding(.vertical, 4)
        }
    }

    private var savedWithProjectNote: String {
        // Import makes ONE sound asset now. The old wording ("written into the
        // package") described the project-wide routing the export wrote into
        // every reel without sound, which is gone.
        if true {
            return String(localized: "Import adds these channels to Assets as one sound source. Place it on the reels it belongs to — nothing is placed for you. It is written as a sound track file when the DCP is exported; sources that are not 48 kHz integer PCM are converted then.")
        }
        return profile.standard == .interop
            // An InterOp CPL has no CompositionMetadataAsset, so there is no
            // MainSoundConfiguration for the routing to set — claiming one
            // would be describing a different package.
            ? String(localized: "The routing is saved with the project and written into the package: it sets the channel order of the sound track file. Sources that are not 48 kHz integer PCM are converted at export.")
            : String(localized: "The routing is saved with the project and written into the package: it sets the CPL's MainSoundConfiguration and the channels of the sound track file. Sources that are not 48 kHz integer PCM are converted at export.")
    }

    @ViewBuilder
    private func routingRow(_ slot: DCPAudioRouting.Slot) -> some View {
        let key = slot.key
        let assignment = routing.assignments[key]

        // Channel label — the number the FILE will use, which is not the key
        // the assignment is stored under outside the Table 3 container.
        HStack(spacing: 6) {
            Text(verbatim: "\(slot.channel)")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .frame(width: 18, alignment: .trailing)
            Text(verbatim: routing.channelDisplayName(key, profile: profile))
        }

        switch slot.role {
        case .mandatorySilence:
            Text("Silence (shall be silent)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("").frame(width: 52)
            Text("")
            Text("")
        case .unusedInGroup:
            Text(verbatim: assignment?.isSilence == true
                 ? String(localized: "Silence")
                 : String(localized: "Unused in \(routing.soundfieldGroup.displayName) — silent"))
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("").frame(width: 52)
            Text("")
            Text("")
        case .optionalChannel(_, let name) where !routing.optionalChannels.contains(key):
            Text(verbatim: String(localized: "Enable “\(name)” in Optional Channels"))
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("").frame(width: 52)
            Text("")
            Text("")
        default:
            if assignment?.isSilence == true {
                Text("Silence")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 4) {
                    clearButton(key)
                }
                .frame(width: 52)
                Text("")
                Text("")
            } else {
                Text(verbatim: assignment?.sourcePath.map(abbreviate) ?? String(localized: "No file"))
                    .font(.caption)
                    .foregroundStyle(assignment?.sourcePath == nil ? Color.secondary : Color.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 4) {
                    Button("…") { browse(for: key) }
                        .help(Text("Browse for a source WAV"))
                    clearButton(key)
                }
                .frame(width: 52)
                channelOfSourcePicker(key, assignment: assignment)
                probeReadout(assignment)
            }
        }
    }

    private func clearButton(_ channel: Int) -> some View {
        Button {
            routing.assignments.removeValue(forKey: channel)
        } label: {
            Image(systemName: "xmark.circle")
        }
        .buttonStyle(.borderless)
        .disabled(routing.assignments[channel]?.isAssigned != true)
        .help(Text("Clear this channel"))
    }

    /// Which channel OF THE SOURCE FILE feeds this DCP channel — not the DCP
    /// channel map, which is the row itself.
    ///
    /// It offered at least two entries for every file, labelled "L (1)" and
    /// "R (2)", so a mono stem on the Center row looked as if it could only be
    /// mapped to L or R — and picking "R (2)" put it on channel 2 of a
    /// 1-channel source. A mono file now shows "Mono" and cannot be changed;
    /// an unprobed file keeps offering two, as before.
    private func channelOfSourcePicker(_ channel: Int,
                                       assignment: DCPChannelAssignment?) -> some View {
        let count = max(assignment?.sourceChannelCount ?? 2,
                        assignment?.channelInFile ?? 1)
        let selection = Binding(
            get: { assignment?.channelInFile ?? 1 },
            set: { routing.assignments[channel]?.channelInFile = $0 }
        )
        return Picker("Source channel", selection: selection) {
            ForEach(1...count, id: \.self) { index in
                Text(verbatim: sourceChannelLabel(index, total: count)).tag(index)
            }
        }
        .labelsHidden()
        .disabled(assignment?.sourcePath == nil || count < 2)
        .help(Text("Which channel of the source file feeds this DCP channel"))
    }

    private func sourceChannelLabel(_ index: Int, total: Int) -> String {
        guard total > 1 else { return String(localized: "Mono") }
        let number = "\(index)"
        return String(localized: "Ch \(number)")
    }

    private func probeReadout(_ assignment: DCPChannelAssignment?) -> some View {
        let text: String
        if let assignment, assignment.sourcePath != nil {
            let bits = assignment.bitDepth.map { "\($0)-bit" } ?? "—"
            let rate = assignment.sourceSampleRateHz.map { "\($0) Hz" } ?? "—"
            let duration = assignment.sourceDurationSeconds.map { String(format: "%.1f s", $0) } ?? "—"
            text = "\(bits) · \(rate) · \(duration)"
        } else {
            text = ""
        }
        return Text(verbatim: text)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    // MARK: Violations

    private var violationsSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(violations, id: \.self) { violation in
                    Label(violation, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            Spacer()
            Button("Cancel", action: onCancel)
                .keyboardShortcut(.cancelAction)
            Button(isEditing ? "Save" : "Import") {
                onImport(routing.sourceFiles(), routing)
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!violations.isEmpty || routing.sourceFiles().isEmpty)
        }
    }

    // MARK: Actions

    private var assignedCount: Int {
        slots.filter { routing.assignments[$0.key]?.isAssigned == true }.count
    }

    private func revalidate() {
        violations = routing.validate(for: profile)
    }

    /// Bring a stored routing into line with the project's profile.
    ///
    /// `useMCA` is not a preference under two of the three profiles — Bv2.1
    /// requires labelling (RDD 52 §10.3.2) and InterOp has no framework to
    /// label with — so the sheet shows no toggle for them and the value must
    /// not be left saying something the package cannot honour. A project whose
    /// profile changed after the routing was made is exactly the case: nobody
    /// re-opened this sheet, and the stale flag would reach the export path.
    private func normalizeForProfile() {
        var wanted = profile.allowsMCALabelling
            ? (profile.requiresMCALabelling ? true : routing.useMCA)
            : false
        // A routing nobody has touched yet carries the model's default, which
        // is Bv2.1's answer (labelling is required there). On a plain ST 429-2
        // project that default would decide something the operator never did —
        // and ST 429-2 does not ask for labels. Start it off, leave every
        // routing with work in it exactly as saved.
        if !profile.requiresMCALabelling, routing.assignments.isEmpty,
           routing.optionalChannels.isEmpty {
            wanted = false
        }
        if routing.useMCA != wanted { routing.useMCA = wanted }
        // Optional channels the profile cannot identify go with it — an
        // enabled D-BOX slot on a SMPTE 429 project is a channel the file
        // will not have.
        let allowed = Set(profile.optionalAudioChannels.map(\.channel))
        let dropped = routing.optionalChannels.subtracting(allowed)
        if !dropped.isEmpty {
            routing.optionalChannels.formIntersection(allowed)
            for channel in dropped { routing.assignments.removeValue(forKey: channel) }
        }
    }

    /// The file's layout, whatever kind of file it is. WAV is parsed here;
    /// a sound MXF needs the essence reader, and without this branch an
    /// imported DCP's audio reported no channel count at all — which is why
    /// picking one filled exactly one slot.
    private func probeSource(_ url: URL) -> (channels: Int, bits: Int, rate: Int, seconds: Double)? {
        if let wav = DCPWAVProbe.probe(url) {
            return (wav.channelCount, wav.bitsPerSample, wav.sampleRateHz, wav.durationSeconds)
        }
        if let pcm = SMPTEMXFWriter.probePCM(url) {
            return (pcm.channelCount, pcm.bitsPerSample, pcm.sampleRateHz, pcm.durationSeconds)
        }
        return nil
    }

    private func assignOne(url: URL, to channel: Int, channelInFile: Int,
                           layout: (channels: Int, bits: Int, rate: Int, seconds: Double)) {
        var assignment = routing.assignments[channel] ?? DCPChannelAssignment()
        assignment.sourcePath = url.path
        assignment.isSilence = false
        assignment.channelInFile = channelInFile
        assignment.sourceChannelCount = layout.channels
        assignment.bitDepth = layout.bits
        assignment.sourceSampleRateHz = layout.rate
        assignment.sourceDurationSeconds = layout.seconds
        routing.assignments[channel] = assignment
    }

    private func browse(for channel: Int) {
        let panel = NSOpenPanel()
        // A sound MXF is a routing source like any other: converting an
        // existing DCP means taking its channels, not re-importing WAVs the
        // operator may not have. `.audio` does not cover MXF.
        panel.allowedContentTypes = [.wav, .audio, .mpeg4Movie, DCPAudioFileTypes.mxf]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let layout = probeSource(url) else {
            violations = [String(localized: "Could not read the channel layout of \(url.lastPathComponent).")]
                + routing.validate(for: profile)
            return
        }
        // A channel-named stem brings its set: "…_L.wav" picked on any row
        // finds "…_R", "…_C", "…_LFE", "…_Ls", "…_Rs" beside it and lays them
        // out by name. Only the first stem of a set does — once the set is in,
        // a row's Browse is a correction and fills that row alone.
        let set = DCPAudioRouting.stemSet(containing: url)
        let setPaths = Set(set.map(\.path))
        if set.count > 1, !routing.assignments.values.contains(where: {
            $0.sourcePath.map(setPaths.contains) == true
        }) {
            applyStems(set)
            return
        }
        // Fanning a multichannel file across the group only means anything on
        // a group slot. `spread` starts from a slot INDEX, so browsing a
        // stereo file into HI used to find no index and return having done
        // nothing at all — a click with no outcome and no explanation.
        let isGroupSlot = routing.soundfieldGroup.channels.contains { $0.number == channel }
        if layout.channels > 1 && isGroupSlot {
            routing.spread(file: url.path, channels: layout.channels,
                           startingAt: channel) { a, _ in
                a.bitDepth = layout.bits
                a.sourceSampleRateHz = layout.rate
                a.sourceDurationSeconds = layout.seconds
            }
        } else {
            assignOne(url: url, to: channel, channelInFile: 1, layout: layout)
        }
        revalidate()
    }

    private func autoAssignFromPanel() {
        let panel = NSOpenPanel()
        // A sound MXF is a routing source like any other: converting an
        // existing DCP means taking its channels, not re-importing WAVs the
        // operator may not have. `.audio` does not cover MXF.
        panel.allowedContentTypes = [.wav, .audio, .mpeg4Movie, DCPAudioFileTypes.mxf]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        // Stems of one set — any one of them, or all six — are the set, laid
        // out by name over a fresh routing. The slot-by-slot pass below only
        // fills undecided slots, so a set picked over an earlier mix came back
        // as "could not place" for every channel the old mix held.
        let sets = panel.urls.map(DCPAudioRouting.stemSet(containing:))
        if let first = sets.first, first.count > 1, sets.allSatisfy({ $0 == first }) {
            applyStems(first)
            return
        }
        let leftovers = routing.autoAssign(files: panel.urls,
                                           profile: profile) { probeSource($0)?.channels }
        // Probe whatever was placed; leftovers stay for manual rows.
        for (channel, assignment) in routing.assignments {
            // Asked of the LENGTH, not the channel count: auto-assign already
            // knows how many channels a file has (it had to, to place it), so
            // a test on the count skipped every file it placed — and a routing
            // with no known length cannot be imported at all.
            guard assignment.sourceDurationSeconds == nil,
                  let path = assignment.sourcePath else { continue }
            var probed = assignment
            applyProbe(url: URL(fileURLWithPath: path), to: &probed)
            routing.assignments[channel] = probed
        }
        if !leftovers.isEmpty {
            let names = leftovers.map(\.lastPathComponent).joined(separator: ", ")
            violations = [String(localized: "Could not place \(names) — assign these manually.")]
                + routing.validate(for: profile)
        }
    }

    private func applyProbe(url: URL, to assignment: inout DCPChannelAssignment) {
        guard let layout = probeSource(url) else { return }
        assignment.sourceChannelCount = layout.channels
        assignment.bitDepth = layout.bits
        assignment.sourceSampleRateHz = layout.rate
        assignment.sourceDurationSeconds = layout.seconds
    }

    private func abbreviate(_ path: String) -> String {
        URL(fileURLWithPath: path).lastPathComponent
    }
}
