import SwiftUI
import AVFoundation
import AlphaSubColor
import AlphaSubJ2K
import AlphaSubDCPWrite
import AlphaSubUI
import AlphaDCPKit
import AlphaSubDCPNaming

// MARK: - Linking a video into the project
//
// Import Video records a video and how it is to become picture — nothing is
// encoded here. Each reel the video is placed on gets its picture track file
// when the DCP is exported, and if the file carries sound it comes in with the
// picture as a sound source, so the same file is never imported twice.
//
// The panel exists to make four decisions visible that a one-click importer
// would make silently, and that a projectionist would have to live with:
//
//   • WHAT PICTURE. A 2.39 film delivered inside an HD master is 1920x803 of
//     picture between two bars. Cropped to that, it fills a Scope container;
//     not cropped, it arrives letterboxed inside one. The crop ratios are the
//     player's own framing guides, so the ratio checked in the viewer is the
//     ratio cut here.
//   • WHAT SHAPE. The picture is fitted into a DCI aspect, letterboxed or
//     pillarboxed, never stretched. The panel shows the container and the
//     essence size it implies so the operator sees 1998x1080 rather than
//     trusting that "Flat" did the right thing.
//   • WHAT RATE. A 23.976 master is not a DCP. Conforming it is legitimate and
//     ordinary, and it plays 0.1 % fast — so the sound has to be pulled the
//     same way. The panel says so rather than rounding quietly.
//   • WHAT COLOUR. There is no way to look at a file and know whether its
//     numbers mean Rec. 709, P3-D65 or Display P3, and they are different
//     pictures. Each choice, and each white-point adaptation, says what it
//     does, because guessing wrong shifts every colour in the package.

struct VideoToDCPSheet: View {

    /// The composition's rate: the picture is made at it, and the source is
    /// conformed or resampled to it.
    let compositionRate: Int
    /// The package being made — it decides the sound's channel layout.
    let packageProfile: DCPProfile
    /// The package's picture data rate, bits per second, for a picture in
    /// the container chosen here — what the size estimate below is worked
    /// out at.
    var bitRate: (DCIContainer) -> Int = { _ in DCIFrameRate.maximumBitRate }
    /// A linked video whose settings are being changed; nil for a new import.
    var editing: DCPPictureSource? = nil
    let onImport: (VideoImport) -> Void
    let onCancel: () -> Void
    /// A file chosen before the sheet opened — Import Video… hands over the
    /// .mov/.mp4/.mkv it was given rather than refusing it and making the
    /// operator find the same file twice. Nil from the File menu.
    var initialSource: URL? = nil

    @State private var source: URL?
    @State private var probe: SourceProbe?
    @State private var container: DCIContainer = .k2
    @State private var aspect: DCIAspect = .flat
    @State private var rateHandling: DCPPictureSource.RateHandling = .conform
    @State private var sourceSpace: ColorSpace = .rec709
    // None keeps the grade's own white. Bradford moved a D65 master to DCI
    // white and gave it a green cast on a projector: measured on Silence of
    // Waves, every colour +0.022 in y (2026-10-05). Now a choice, not the
    // default.
    @State private var adaptation: ChromaticAdaptation = .none
    /// "" is the whole frame; otherwise a preset's label or
    /// `ViewerRatioGuide.customLabel` — the vocabulary the viewer's framing
    /// guides use.
    @State private var cropLabel = ""
    @State private var customRatioText = "2.39"
    /// One decoded frame, for the framing preview.
    @State private var frame: CGImage?
    /// The file's audio tracks, when it has any.
    @State private var soundLayout: DCPVideoAudio.Layout?
    @State private var importSound = true
    @State private var soundGroup: DCPSoundfieldGroup = .fiveOne
    /// Routing slot key → the video's channel (counted across its audio
    /// tracks); 0 is silence.
    @State private var soundMap: [Int: Int] = [:]

    struct SourceProbe: Equatable {
        var width: Int
        var height: Int
        var frameRate: Double
        var duration: Double
        var isExactDCIRate: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(editing == nil ? String(localized: "Import Video") : String(localized: "Video Settings"))
                .font(.headline)
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 12)

            Form {
                Section {
                    HStack {
                        Text(source?.lastPathComponent ?? String(localized: "No file chosen"))
                            .foregroundStyle(source == nil ? .secondary : .primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        if editing == nil {
                            Button("Choose…") { chooseSource() }
                        }
                    }
                    if let probe {
                        LabeledContent(String(localized: "Source")) {
                            Text(verbatim: "\(probe.width)×\(probe.height) · \(String(format: "%.3f", probe.frameRate)) fps · \(timecodeish(probe.duration))")
                                .foregroundStyle(.secondary)
                                .font(.callout)
                        }
                    }
                }

                framingSection

                Section(String(localized: "Picture")) {
                    Picker(String(localized: "Container"), selection: $container) {
                        Text(verbatim: "2K").tag(DCIContainer.k2)
                        Text(verbatim: "4K").tag(DCIContainer.k4)
                    }
                    Picker(String(localized: "Aspect"), selection: $aspect) {
                        Text("Flat (1.85)").tag(DCIAspect.flat)
                        Text("Scope (2.39)").tag(DCIAspect.scope)
                        Text("Full container (1.90)").tag(DCIAspect.full)
                    }
                    LabeledContent(String(localized: "Essence size")) {
                        Text(verbatim: "\(profile.size.width)×\(profile.size.height)")
                            .foregroundStyle(.secondary)
                    }
                }

                Section(String(localized: "Frame rate")) {
                    LabeledContent(String(localized: "Made at")) {
                        let rateText = "\(compositionRate)"
                        Text(String(localized: "\(rateText) fps — the composition's rate"))
                            .foregroundStyle(.secondary)
                    }
                    if DCIFrameRate(rawValue: compositionRate) == nil {
                        let rateText = "\(compositionRate)"
                        Label(String(localized: "The composition runs at \(rateText) fps, which DCI does not allow for picture. Set it to 24, 25, 30, 48, 50 or 60 before exporting."),
                              systemImage: "xmark.octagon")
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                    if let probe, !matchesSource(probe) {
                        Picker(String(localized: "Source is a different rate"), selection: $rateHandling) {
                            Text("Conform — keep every frame, play \(speedChange(probe))")
                                .tag(DCPPictureSource.RateHandling.conform)
                            Text("Resample — hold the running time, repeat or drop frames")
                                .tag(DCPPictureSource.RateHandling.resample)
                        }
                        .pickerStyle(.radioGroup)
                        if rateHandling == .conform {
                            Label("The sound must be pulled the same way, or picture and sound drift apart.",
                                  systemImage: "exclamationmark.triangle")
                                .font(.callout)
                                .foregroundStyle(.orange)
                        }
                    }
                }

                colourSection

                if editing == nil, soundLayout != nil {
                    soundSection
                }

                if let probe {
                    Section(String(localized: "When the DCP is exported")) {
                        LabeledContent(String(localized: "Frames")) {
                            Text(verbatim: "\(estimatedFrames(probe))")
                                .foregroundStyle(.secondary)
                        }
                        // Both numbers matter before starting, not after. The
                        // intermediates are written beside the output, so the
                        // volume the operator picks has to hold roughly twice
                        // the essence — and finding that out at 80 % through a
                        // feature is finding it out too late.
                        LabeledContent(String(localized: "Essence, at most")) {
                            Text(verbatim: byteSize(estimatedFrames(probe) * profile.frameRate.frameBytes(atBitRate: bitRate(profile.container))))
                                .foregroundStyle(.secondary)
                        }
                        Label("Nothing is encoded now. Each reel the video is placed on gets a picture track file for its own span when the DCP is exported, in the export's queue.",
                              systemImage: "clock.arrow.circlepath")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }

                if !profile.conformanceProblems.isEmpty {
                    Section {
                        ForEach(profile.conformanceProblems, id: \.self) { problem in
                            Label(problem, systemImage: "xmark.octagon")
                                .foregroundStyle(.red)
                        }
                    }
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button(editing == nil ? String(localized: "Import") : String(localized: "Save")) { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(source == nil || probe == nil)
            }
            .padding(16)
        }
        .frame(width: 660, height: 880)
        .onAppear {
            if let initialSource, source == nil { adopt(initialSource) }
            if let editing { adoptSettings(of: editing) }
        }
    }

    // MARK: Framing

    private var framingSection: some View {
        Section(String(localized: "Framing")) {
            Picker(String(localized: "Crop to"), selection: $cropLabel) {
                Text(wholeFrameLabel).tag("")
                ForEach(ViewerRatioGuide.presets) { guide in
                    Text(verbatim: "\(guide.label) : 1").tag(guide.label)
                }
                Text("Custom…").tag(ViewerRatioGuide.customLabel)
            }
            .onChange(of: cropLabel) { _, _ in adoptCropAspect() }
            if cropLabel == ViewerRatioGuide.customLabel {
                LabeledContent(String(localized: "Ratio")) {
                    TextField("", text: $customRatioText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 80)
                        .onSubmit(adoptCropAspect)
                }
            }
            if let probe {
                FramingPreview(frame: frame,
                               sourceSize: CGSize(width: probe.width, height: probe.height),
                               crop: effectiveCrop(probe),
                               essence: profile.size)
                    .frame(height: 140)
                LabeledContent(String(localized: "Picture area")) {
                    Text(verbatim: areaDescription(probe))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            Text("The crop is centred: the bars of a letterboxed or pillarboxed master come off both sides equally. The aspect follows the ratio you crop to; change it below if the delivery asks for another.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var wholeFrameLabel: String {
        guard let probe else { return String(localized: "Whole frame") }
        let size = "\(probe.width)×\(probe.height)"
        return String(localized: "Whole frame (\(size))")
    }

    /// The ratio chosen to crop to, or nil for the whole frame.
    private var cropRatio: Double? {
        if let preset = ViewerRatioGuide.preset(labelled: cropLabel) { return preset.ratio }
        if cropLabel == ViewerRatioGuide.customLabel,
           let typed = Double(customRatioText.replacingOccurrences(of: ",", with: ".")) {
            return ViewerRatioGuide.custom(ratio: typed).ratio
        }
        return nil
    }

    /// The crop in source pixels, or nil when it is the whole frame.
    private func effectiveCrop(_ probe: SourceProbe) -> CGRect? {
        guard let ratio = cropRatio else { return nil }
        let rect = DCDMFrameConverter.centeredCrop(sourceWidth: probe.width,
                                                   sourceHeight: probe.height, ratio: ratio)
        return rect == CGRect(x: 0, y: 0, width: probe.width, height: probe.height) ? nil : rect
    }

    /// Cropping to 2.39 means Scope: the aspect follows the ratio, and stays
    /// the operator's to change.
    private func adoptCropAspect() {
        let ratio = cropRatio ?? probe.map { Double($0.width) / Double(max(1, $0.height)) }
        if let ratio { aspect = DCIAspect.closest(toRatio: ratio) }
    }

    /// "1920×803 of 1920×1080 → 2048×857 in 2048×858"
    private func areaDescription(_ probe: SourceProbe) -> String {
        let crop = effectiveCrop(probe) ?? CGRect(x: 0, y: 0, width: probe.width, height: probe.height)
        let placed = DCDMFrameConverter.fit(sourceWidth: Int(crop.width), sourceHeight: Int(crop.height),
                                            into: profile.size)
        let picture = "\(Int(crop.width))×\(Int(crop.height))"
        let whole = "\(probe.width)×\(probe.height)"
        let landed = "\(Int(placed.width))×\(Int(placed.height))"
        let essence = "\(profile.size.width)×\(profile.size.height)"
        return String(localized: "\(picture) of \(whole) → \(landed) in \(essence)")
    }

    // MARK: Sound

    /// The video's own sound, offered in the same step: one import for a
    /// file that is both picture and mix. Channels are counted across its
    /// audio tracks in order — a ProRes master with six mono tracks is 1 to 6.
    private var soundSection: some View {
        Section(String(localized: "Sound")) {
            Toggle(String(localized: "Import its sound as well"), isOn: $importSound)
            if let soundLayout {
                Text(verbatim: soundDescription(soundLayout))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if importSound, let soundLayout {
                Picker(String(localized: "Layout"), selection: $soundGroup) {
                    ForEach(DCPSoundfieldGroup.allCases, id: \.self) { group in
                        Text(verbatim: group.displayName).tag(group)
                    }
                }
                .onChange(of: soundGroup) { _, _ in resetSoundMap() }
                ForEach(soundSlots, id: \.key) { slot in
                    Picker(selection: soundBinding(slot.key)) {
                        Text("Silence").tag(0)
                        ForEach(1...max(1, soundLayout.totalChannels), id: \.self) { channel in
                            let channelText = "\(channel)"
                            Text(String(localized: "Ch \(channelText)")).tag(channel)
                        }
                    } label: {
                        Text(verbatim: "\(slot.channel) · \(slotLabel(slot))")
                    }
                }
                Text("It goes into Assets as a sound source beside the picture, and is written as a sound track file for each reel it is on when the DCP is exported.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var soundSlots: [DCPAudioRouting.Slot] {
        DCPAudioRouting(soundfieldGroup: soundGroup).slots(for: packageProfile)
    }

    private func slotLabel(_ slot: DCPAudioRouting.Slot) -> String {
        switch slot.role {
        case .mainGroup(let label), .optionalChannel(let label, _): return label
        case .mandatorySilence, .unusedInGroup: return "–"
        }
    }

    private func soundBinding(_ key: Int) -> Binding<Int> {
        Binding(get: { soundMap[key] ?? 0 }, set: { soundMap[key] = $0 })
    }

    /// "6 audio channels in 6 tracks (1, 1, 1, 1, 1, 1)"
    private func soundDescription(_ layout: DCPVideoAudio.Layout) -> String {
        let channels = "\(layout.totalChannels)"
        let tracks = "\(layout.channelsPerTrack.count)"
        let shape = layout.channelsPerTrack.map(String.init).joined(separator: ", ")
        return String(localized: "\(channels) audio channels in \(tracks) tracks (\(shape))")
    }

    /// The n-th channel of the track that is this layout onto the layout's
    /// n-th slot, as far as both go (`DCPVideoAudio.Layout.channelSpan`).
    private func resetSoundMap() {
        soundMap = soundLayout?.proposedChannelMap(for: soundGroup, profile: packageProfile) ?? [:]
    }

    /// The routing Import hands over, or nil when the sound is not imported.
    private func soundRouting() -> DCPAudioRouting? {
        guard importSound, editing == nil, let soundLayout, let source else { return nil }
        var routing = DCPAudioRouting(soundfieldGroup: soundGroup,
                                      useMCA: packageProfile.requiresMCALabelling)
        for slot in soundSlots {
            guard let channel = soundMap[slot.key], channel > 0 else { continue }
            var assignment = DCPChannelAssignment(sourcePath: source.path, channelInFile: channel)
            assignment.sourceChannelCount = soundLayout.totalChannels
            // Read out at 48 kHz / 24 bits at export, whatever the video holds.
            assignment.bitDepth = 24
            assignment.sourceSampleRateHz = 48000
            assignment.sourceDurationSeconds = soundLayout.durationSeconds
            routing.assignments[slot.key] = assignment
        }
        return routing.hasAssignedSources ? routing : nil
    }

    // MARK: Colour

    private var colourSection: some View {
        Section(String(localized: "Colour")) {
            Picker(String(localized: "Interpret source as"), selection: $sourceSpace) {
                ForEach(ColorSpace.displayTargets, id: \.self) { space in
                    Text(verbatim: label(for: space)).tag(space)
                }
            }
            Text(verbatim: note(for: sourceSpace))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Picker(String(localized: "White point adaptation"), selection: $adaptation) {
                ForEach(ChromaticAdaptation.allCases, id: \.self) { method in
                    Text(verbatim: adaptationLabel(method)).tag(method)
                }
            }
            Text(verbatim: explanation(for: adaptation))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let hint = adaptationHint {
                Label(hint, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("The picture is converted to ST 428-1 X'Y'Z' at 12 bits — the only colour a DCP may carry. Getting the source wrong shifts every colour in the package.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func label(for space: ColorSpace) -> String {
        switch space {
        case .sRGB: return "sRGB"
        case .rec709: return "Rec. 709 (BT.1886, gamma 2.4)"
        case .rec709Gamma22: return "Rec. 709, gamma 2.2"
        case .dciP3: return "DCI-P3 (DCI white, gamma 2.6)"
        case .p3D65Gamma26: return "P3-D65 (D65 white, gamma 2.6)"
        case .p3D65: return "Display P3 (D65, sRGB curve)"
        case .dcdmXYZ: return "X'Y'Z'"
        }
    }

    private func note(for space: ColorSpace) -> String {
        switch space {
        case .sRGB:
            return String(localized: "Computer and web video: Rec. 709 primaries on the sRGB curve.")
        case .rec709:
            return String(localized: "Broadcast and most HD masters: Rec. 709 primaries, D65 white, gamma 2.4.")
        case .rec709Gamma22:
            return String(localized: "Rec. 709 material graded for a gamma 2.2 display.")
        case .dciP3:
            return String(localized: "A cinema master graded on a DCI projector: P3 primaries at DCI white, gamma 2.6.")
        case .p3D65Gamma26:
            return String(localized: "The common cinema mastering space: P3 primaries at D65 white, gamma 2.6 — a P3-D65 DSM or DCDM master.")
        case .p3D65:
            return String(localized: "P3 primaries and D65 white on the sRGB curve — Apple's Display P3, a computer-display space rather than a mastering one.")
        case .dcdmXYZ:
            return ""
        }
    }

    private func adaptationLabel(_ method: ChromaticAdaptation) -> String {
        switch method {
        case .bradford: return "Bradford"
        case .vonKries: return "Von Kries"
        case .none: return String(localized: "None (direct matrix)")
        }
    }

    /// What each adaptation does to the picture. The DCP's own white is DCI
    /// white; every choice here is about what happens to the SOURCE's white
    /// on the way there.
    private func explanation(for method: ChromaticAdaptation) -> String {
        switch method {
        case .bradford:
            return String(localized: "Moves the source white to DCI white (x 0.314, y 0.351) — the white a cinema projector is calibrated to, slightly greener and warmer than D65. Whites reach the projector's full 48 cd/m², but every colour moves with them, so a D65 grade gains a green cast. A creative choice, not a correction.")
        case .vonKries:
            return String(localized: "The same move to DCI white, with an older model of the eye's cone response. It differs from Bradford only slightly, mostly in saturated blues and purples; choose it to match a pipeline that uses it.")
        case .none:
            return String(localized: "Keeps the source white as it is: a D65 master stays D65 on screen, a little bluer than DCI white. This is how a P3-D65 grade made for a D65 white is delivered. A projector calibrated to DCI white reaches D65 white only up to about 42 of its 48 cd/m² — its blue runs out first — so the brightest whites of a master that uses full-level white are limited by the projector.")
        }
    }

    private var adaptationHint: String? {
        if sourceSpace.whitePoint == .dci {
            return String(localized: "This source is already at DCI white, so the adaptation changes nothing.")
        }
        if sourceSpace.whitePoint == .d65 && adaptation != .none {
            return String(localized: "This master was graded on a D65 white and is usually delivered without adaptation (None). Bradford or Von Kries turns its white into DCI white, and every colour shifts towards green.")
        }
        return nil
    }

    // MARK: Derived

    private var profile: DCIProfile {
        DCIProfile(container: container, aspect: aspect,
                   frameRate: DCIFrameRate(rawValue: compositionRate) ?? .fps24)
    }

    private func matchesSource(_ probe: SourceProbe) -> Bool {
        abs(probe.frameRate - Double(compositionRate)) < 0.001
    }

    /// "0.1 % fast" reads better than a ratio, and it is the number that tells
    /// an operator how far the sound has to be pulled.
    private func speedChange(_ probe: SourceProbe) -> String {
        guard probe.frameRate > 0 else { return "" }
        let percent = (Double(compositionRate) / probe.frameRate - 1) * 100
        let direction = percent >= 0 ? String(localized: "fast") : String(localized: "slow")
        return String(format: "%.2f%% %@", abs(percent), direction)
    }

    private func estimatedFrames(_ probe: SourceProbe) -> Int {
        switch rateHandling {
        case .conform:
            // Every source frame is kept, so the count is the source's.
            return max(1, Int((probe.duration * probe.frameRate).rounded()))
        case .resample:
            // The running time is held, so the count is the target's.
            return max(1, Int((probe.duration * Double(compositionRate)).rounded()))
        }
    }

    private func byteSize(_ bytes: Int) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(bytes))
    }

    private func timecodeish(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%02d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }

    // MARK: Actions

    private func chooseSource() {
        let urls = AssetImportService.openVideoPanel()
        guard let url = urls.first else { return }
        adopt(url)
    }

    private func adopt(_ url: URL) {
        source = url
        probe = Self.probeSource(url)
        cropLabel = ""
        applyProbeDefaults()
        loadFrame(url)
        soundLayout = DCPVideoAudio.layout(of: url)
        importSound = soundLayout != nil
        if let soundLayout {
            let total = soundLayout.totalChannels
            soundGroup = soundLayout.suggestedSoundfieldGroup
                ?? (total >= 6 ? .fiveOne : total >= 2 ? .stereo : .mono)
            resetSoundMap()
        }
    }

    /// The settings of a linked video being edited.
    private func adoptSettings(of source: DCPPictureSource) {
        container = source.container
        aspect = source.aspect
        sourceSpace = source.colorSpace
        adaptation = source.adaptation
        rateHandling = source.rateHandling
        if let crop = source.crop, crop.height > 0 {
            let ratio = Double(crop.width) / Double(crop.height)
            if let preset = ViewerRatioGuide.presets.first(where: { abs($0.ratio - ratio) < 0.01 }) {
                cropLabel = preset.label
            } else {
                cropLabel = ViewerRatioGuide.customLabel
                customRatioText = String(format: "%.2f", ratio)
            }
        }
    }

    /// Prefill from what the file IS, so the common case is one click and the
    /// unusual case is visible rather than hidden behind a default.
    private func applyProbeDefaults() {
        guard let probe else { return }
        container = DCIContainer.fitting(width: probe.width, height: probe.height)
        aspect = DCIAspect.closest(toRatio: Double(probe.width) / Double(max(1, probe.height)))
    }

    /// A frame a tenth of the way in: past the leader, which is black.
    private func loadFrame(_ url: URL) {
        frame = nil
        let seconds = (probe?.duration ?? 0) * 0.1
        Task {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 1280, height: 1280)
            let result = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600))
            if source == url { frame = result?.image }
        }
    }

    private func create() {
        guard let source, let probe else { return }
        let picture = DCPPictureSource(
            id: editing?.id ?? UUID(),
            name: editing?.name ?? source.deletingPathExtension().lastPathComponent,
            path: source.path,
            sourceWidth: probe.width, sourceHeight: probe.height,
            sourceFrameRate: probe.frameRate, durationSeconds: probe.duration,
            container: container, aspect: aspect,
            colorSpace: sourceSpace, adaptation: adaptation,
            rateHandling: rateHandling,
            crop: effectiveCrop(probe).map(DCPPictureSource.Crop.init))
        onImport(VideoImport(picture: picture, sound: soundRouting()))
    }

    static func probeSource(_ url: URL) -> SourceProbe? {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .video).first else { return nil }
        let size = track.naturalSize.applying(track.preferredTransform)
        let fps = Double(track.nominalFrameRate)
        return SourceProbe(width: Int(abs(size.width).rounded()),
                           height: Int(abs(size.height).rounded()),
                           frameRate: fps,
                           duration: CMTimeGetSeconds(asset.duration),
                           isExactDCIRate: DCIFrameRate.nearest(to: fps).exact)
    }
}

/// What the crop takes and where it lands: the source frame with everything
/// outside the crop dimmed, beside the DCI essence frame with the cropped
/// picture placed in it. Geometry, not colour — the frame is shown as decoded.
private struct FramingPreview: View {
    let frame: CGImage?
    let sourceSize: CGSize
    /// Top-left origin, source pixels; nil is the whole frame.
    let crop: CGRect?
    let essence: (width: Int, height: Int)

    private var cropRect: CGRect { crop ?? CGRect(origin: .zero, size: sourceSize) }

    var body: some View {
        HStack(spacing: 12) {
            sourcePane
            Image(systemName: "arrow.right")
                .foregroundStyle(.secondary)
            essencePane
        }
    }

    private var sourcePane: some View {
        Canvas { context, size in
            let scale = min(size.width / sourceSize.width, size.height / sourceSize.height)
            let drawn = CGRect(x: (size.width - sourceSize.width * scale) / 2,
                               y: (size.height - sourceSize.height * scale) / 2,
                               width: sourceSize.width * scale, height: sourceSize.height * scale)
            if let frame {
                context.draw(Image(decorative: frame, scale: 1), in: drawn)
            } else {
                context.fill(Path(drawn), with: .color(.gray.opacity(0.35)))
            }
            let kept = CGRect(x: drawn.minX + cropRect.minX * scale, y: drawn.minY + cropRect.minY * scale,
                              width: cropRect.width * scale, height: cropRect.height * scale)
            var outside = Path(drawn)
            outside.addRect(kept)
            context.fill(outside, with: .color(.black.opacity(0.65)), style: FillStyle(eoFill: true))
            context.stroke(Path(kept), with: .color(.accentColor), lineWidth: 1.5)
        }
    }

    private var essencePane: some View {
        Canvas { context, size in
            let ew = CGFloat(essence.width), eh = CGFloat(essence.height)
            let scale = min(size.width / ew, size.height / eh)
            let box = CGRect(x: (size.width - ew * scale) / 2, y: (size.height - eh * scale) / 2,
                             width: ew * scale, height: eh * scale)
            context.fill(Path(box), with: .color(.black))
            let placed = DCDMFrameConverter.fit(sourceWidth: Int(cropRect.width),
                                                sourceHeight: Int(cropRect.height), into: essence)
            let target = CGRect(x: box.minX + placed.minX * scale, y: box.minY + placed.minY * scale,
                                width: placed.width * scale, height: placed.height * scale)
            if let frame, let picture = frame.cropping(to: thumbnailRect(cropRect, in: frame)) {
                context.draw(Image(decorative: picture, scale: 1), in: target)
            } else {
                context.fill(Path(target), with: .color(.gray.opacity(0.35)))
            }
            context.stroke(Path(box), with: .color(.secondary), lineWidth: 1)
        }
    }

    /// The thumbnail is smaller than the source: the crop, in its pixels.
    private func thumbnailRect(_ rect: CGRect, in image: CGImage) -> CGRect {
        let sx = CGFloat(image.width) / max(1, sourceSize.width)
        let sy = CGFloat(image.height) / max(1, sourceSize.height)
        return CGRect(x: rect.minX * sx, y: rect.minY * sy,
                      width: rect.width * sx, height: rect.height * sy).integral
    }
}

/// What Import Video decided: the linked picture, and the routing of the
/// video's own sound when it is imported as well.
struct VideoImport {
    var picture: DCPPictureSource
    var sound: DCPAudioRouting?
}
