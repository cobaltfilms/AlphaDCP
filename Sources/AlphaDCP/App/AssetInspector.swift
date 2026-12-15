import SwiftUI
import AppKit
import AlphaSubCore
import AlphaSubDCPRead
import AlphaDCPKit

// MARK: - Inspect
//
// Everything known about the row selected in the Assets bin, in one place.
//
// The Bin's rows are deliberately terse — name, duration, rate — because a bin
// is for finding things, not for reading them. The questions that then come up
// (what edit rate is this really? is it encrypted, and under which key? is it
// the same file the CPL references? where is it used?) had no answer anywhere
// in the window short of unwrapping the essence or reading the XML.
//
// Two kinds of row, so two bodies: a `DCPPoolAsset` is a file on disk, and a
// `DCPSubtitleSource` is a project entity with cues and a binding. Both end
// with where the thing is used, which is the question a versioning tool is
// actually asked.

struct AssetInspector: View {
    let store: DCPProjectStore
    @ObservedObject var model: AlphaDCPModel

    /// The bin row to describe. Nil shows the empty state.
    ///
    /// Read from the model on every redraw, never handed in. A torn-off
    /// Inspect window is built once, and a `let` given to it then stayed the
    /// row selected at that moment: the window went on describing one asset
    /// whatever was clicked afterwards (#25).
    private var selectedID: UUID? { model.selectedBinItemID }

    /// The raw `asdcp-info` dump, loaded on demand: probing is a subprocess
    /// per file, so it does not run just because a row was clicked.
    @State private var probeDump: String?
    @State private var probeError: String?
    @State private var isProbing = false
    /// In-flight rename, scoped to the asset it was typed for so switching
    /// rows can never write one asset's draft onto another.
    /// The key the Name field holds the selection under (`AssetLink`).
    static let nameHold = "inspect.name"
    @State private var nameDraftID: UUID?
    @State private var nameDraft = ""

    var body: some View {
        ScrollView {
            if let id = selectedID, let asset = store.project.assetPool.asset(id: id) {
                VStack(alignment: .leading, spacing: 16) {
                    header(title: asset.name,
                           subtitle: asset.localizedEssenceTypeLabel,
                           symbol: symbol(for: asset.kind),
                           colour: colour(for: asset.kind))
                    assetFields(asset)
                    usage(of: id)
                    fileActions(path: asset.path)
                    probeSection(asset)
                }
                .padding()
                .id(id)
            } else if let id = selectedID, let video = store.pictureSource(id) {
                VStack(alignment: .leading, spacing: 16) {
                    header(title: video.name,
                           subtitle: String(localized: "Linked video"),
                           symbol: "link",
                           colour: DCPPalette.picture)
                    pictureSourceFields(video)
                    usage(of: id)
                }
                .padding()
                .id(id)
            } else if let id = selectedID, let sound = store.soundSource(id) {
                VStack(alignment: .leading, spacing: 16) {
                    header(title: sound.name,
                           subtitle: String(localized: "Sound source"),
                           symbol: "link",
                           colour: DCPPalette.sound)
                    soundSourceFields(sound)
                    usage(of: id)
                }
                .padding()
                .id(id)
            } else if let id = selectedID, let source = store.project.subtitleSource(id) {
                VStack(alignment: .leading, spacing: 16) {
                    header(title: source.name,
                           subtitle: sourceKindLabel(source),
                           symbol: source.origin.isPassthrough ? "lock.doc" : "captions.bubble.fill",
                           colour: DCPPalette.subtitle)
                    sourceFields(source)
                    usage(of: id)
                    // Only an external source has a file to reveal; an embedded
                    // one lives inside the project archive.
                    if let path = source.origin.path {
                        fileActions(path: path)
                    }
                }
                .padding()
                .id(id)
            } else {
                ContentUnavailableView {
                    Label("Nothing Selected", systemImage: "sidebar.squares.left")
                } description: {
                    Text("Select a row in the Assets tab to see everything the project knows about it.")
                }
                .padding(.top, 40)
            }
        }
        // A new selection invalidates the previous file's probe — showing one
        // file's essence dump under another file's name is worse than showing
        // none.
        .onChange(of: selectedID) { _, _ in
            probeDump = nil
            probeError = nil
            isProbing = false
        }
    }

    // MARK: Renaming

    private func commitName(_ asset: DCPPoolAsset) {
        guard nameDraftID == asset.id else { return }
        nameDraftID = nil
        guard nameDraft.trimmingCharacters(in: .whitespacesAndNewlines) != asset.name else { return }
        store.snapshotForUndo()
        store.renamePoolAsset(asset.id, to: nameDraft)
        model.markDirty()
    }

    // MARK: Header

    private func header(title: String, subtitle: String,
                        symbol: String, colour: Color) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(colour)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if !subtitle.isEmpty {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: Pool asset

    /// "2048 858" as "2048 × 858", "24 1" as "24/1": a stored pair of
    /// numbers with its separator. Anything else is shown as it is.
    static func pair(_ raw: String, joinedBy separator: String) -> String {
        let parts = raw.split(whereSeparator: \.isWhitespace)
        guard parts.count == 2, parts.allSatisfy({ Int($0) != nil }) else { return raw }
        return "\(parts[0])\(separator)\(parts[1])"
    }

    @ViewBuilder
    private func assetFields(_ asset: DCPPoolAsset) -> some View {
        FieldGroup(title: String(localized: "Essence")) {
            Field(String(localized: "Kind"), kindLabel(asset.kind))
            Field(String(localized: "Essence type"),
                  asset.essenceTypeLabel.isEmpty ? "—" : asset.localizedEssenceTypeLabel)
            // Labelled by what the number actually counts: a loose WAV's is a
            // sampling rate (48000/1 Hz), a sound MXF's is the package's
            // picture rate like every other track file. Calling the latter Hz
            // made a correct 25 fps sound asset read as a fault.
            Field(asset.editRateIsSamplingRate
                  ? String(localized: "Sample rate") : String(localized: "Edit rate"),
                  "\(asset.editRateNum)/\(asset.editRateDen)"
                  + " " + (asset.editRateIsSamplingRate ? "Hz" : String(localized: "fps")))
            Field(String(localized: "Duration"),
                  "\(asset.formattedDuration)  ·  "
                  + (asset.editRateIsSamplingRate
                     ? String(localized: "\(asset.durationEditUnits) samples")
                     : String(localized: "\(asset.durationEditUnits) frames")))
            if let channels = asset.channelCount {
                Field(String(localized: "Channels"), "\(channels)")
            }
            // Both are stored as the MXF and the CPL write them, two numbers
            // and a space ("2048 858", "24 1"), which read as two values.
            if let aspect = asset.aspectRaw {
                Field(String(localized: "Screen aspect"), Self.pair(aspect, joinedBy: " × "))
            }
            if let rate = asset.frameRateRaw {
                Field(String(localized: "Declared frame rate"), Self.pair(rate, joinedBy: "/"))
            }
        }

        FieldGroup(title: String(localized: "Identity")) {
            Field(String(localized: "Bin id"), asset.id.uuidString, monospaced: true)
            // The MXF-internal AssetUUID is what a CPL references — the value
            // to match against when a package says it cannot find a track file.
            Field(String(localized: "Asset UUID"),
                  asset.assetUUID?.uuidString ?? String(localized: "not probed"),
                  monospaced: true)
            if let language = asset.language, !language.isEmpty {
                Field(String(localized: "Language"), language)
            }
        }

        FieldGroup(title: String(localized: "Encryption")) {
            Field(String(localized: "Encrypted"),
                  asset.isEncrypted ? String(localized: "Yes") : String(localized: "No"))
            if asset.isEncrypted {
                // The key ID, never key material: this is the value a KDM has
                // to cover, and it is the only encryption fact worth showing.
                Field(String(localized: "Content key ID"),
                      asset.keyID?.uuidString ?? String(localized: "unknown"),
                      monospaced: true)
            }
        }

        FieldGroup(title: String(localized: "File")) {
            // The name is editable here as well as in the Bin, because this is
            // where an operator is looking when they realise which asset it
            // is. Project state only — the file on disk keeps its own name,
            // shown on the next line, and nothing written into a package
            // reads this.
            HStack(spacing: 8) {
                Text("Name")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 90, alignment: .leading)
                TextField("", text: Binding(
                    get: { nameDraftID == asset.id ? nameDraft : asset.name },
                    set: { nameDraftID = asset.id; nameDraft = $0 }
                ))
                .textFieldStyle(.roundedBorder)
                .onSubmit { commitName(asset) }
                .onChange(of: selectedID) { _, _ in nameDraftID = nil }
                // While a name is typed here, a click on a clip elsewhere
                // only points at its row: selecting it would drop the name.
                .onChange(of: nameDraftID, initial: true) { _, id in
                    model.assetLink.setHold(Self.nameHold, id != nil)
                }
                .onDisappear { model.assetLink.setHold(Self.nameHold, false) }
            }
            Field(String(localized: "File name"), asset.fileName, monospaced: true, wraps: true)
            Field(String(localized: "Path"), asset.path, monospaced: true, wraps: true)
            Field(String(localized: "On disk"), fileStatus(asset.path))
            if let size = fileSize(asset.path) {
                Field(String(localized: "Size"), size)
            }
            if !asset.canPlaceOnReel {
                Field(String(localized: "Placeable"),
                      String(localized: "No — a WAV is a routing source, not reel essence"))
            }
        }
        soundChannelFields(asset)
    }

    // MARK: Sound channels (#18)

    /// Where a sound asset's channels are edited, from its own Inspect panel:
    /// the same Import Audio sheet as the Bin's right-click.
    @ViewBuilder
    private func soundChannelFields(_ asset: DCPPoolAsset) -> some View {
        switch SoundChannelEditing.forBinItem(asset.id, in: store) {
        case .importWAV:
            FieldGroup(title: String(localized: "Channels")) {
                Text("A WAV gets its channel layout when it becomes a sound asset.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Import as Sound Asset…") { model.editChannels(of: asset.id) }
                    .controlSize(.small)
                    .help(String(localized: "Open Import Audio with this file: its channels are wrapped into one sound track file and added to Assets, ready to place on a reel."))
            }
        case .wrappedTrackFile:
            FieldGroup(title: String(localized: "Channels")) {
                Text("This sound track file is already wrapped: its channels and their layout are inside it. Unwrap Essence… gives its WAV back, to import again with another layout.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .editSource, .notSound:
            EmptyView()
        }
    }

    // MARK: Picture source

    @ViewBuilder
    private func pictureSourceFields(_ source: DCPPictureSource) -> some View {
        let size = source.aspect.size(in: source.container)
        FieldGroup(title: String(localized: "Picture")) {
            Field(String(localized: "Source"),
                  String(format: "%d×%d · %.3f ", source.sourceWidth, source.sourceHeight, source.sourceFrameRate)
                  + String(localized: "fps"))
            if let crop = source.crop {
                Field(String(localized: "Crop"), "\(crop.width)×\(crop.height) @ \(crop.x),\(crop.y)")
            }
            Field(String(localized: "Becomes"), "\(source.container.namingTag) \(source.aspect.namingTag) · \(size.width)×\(size.height)")
            Field(String(localized: "Colour"), source.colorSpace.identifier + " · " + source.adaptation.rawValue)
            Field(String(localized: "File"), URL(fileURLWithPath: source.path).lastPathComponent, monospaced: true, wraps: true)
            Button("Settings…") { model.editPictureSource(source.id) }
                .controlSize(.small)
            Text("Encoded to a picture track file for each reel it is on, when the DCP is exported.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Sound source

    @ViewBuilder
    private func soundSourceFields(_ source: DCPSoundSource) -> some View {
        FieldGroup(title: String(localized: "Sound")) {
            Field(String(localized: "Layout"), source.layout.displayName)
            Field(String(localized: "Duration"), String(format: "%.1f s", source.durationSeconds))
            ForEach(source.routing.sourceFiles(), id: \.self) { url in
                Field(String(localized: "File"), url.lastPathComponent, monospaced: true, wraps: true)
            }
            Text("Converted to a sound track file for each reel it is on, when the DCP is exported.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Edit Audio Channels…") { model.editChannels(of: source.id) }
                .help(String(localized: "Change which file feeds each channel, replace a file, or change the layout. Every reel this sound is on keeps it."))
        }
    }

    // MARK: Subtitle source

    @ViewBuilder
    private func sourceFields(_ source: DCPSubtitleSource) -> some View {
        FieldGroup(title: String(localized: "Subtitle")) {
            Field(String(localized: "Language"),
                  source.language.isEmpty ? "—" : source.language)
            Field(String(localized: "Cues"), "\(source.cachedCueCount)")
            if let format = source.formatLabel {
                Field(String(localized: "Format"), format)
            }
            Field(String(localized: "Origin"), sourceKindLabel(source))
            Field(String(localized: "Binding"), bindingLabel(source.binding))
        }

        let style = source.style
        FieldGroup(title: String(localized: "Appearance")) {
            Field(String(localized: "Font size"),
                  style.sizePoints.map { "\($0) pt" } ?? String(localized: "not set"))
            Field(String(localized: "Colour"),
                  style.colorAARRGGBB ?? String(localized: "not set"), monospaced: true)
            Field(String(localized: "Effect"),
                  style.effect.map { "\($0)" } ?? String(localized: "not set"))
            Field(String(localized: "Effect colour"),
                  style.effectColorAARRGGBB ?? String(localized: "not set"), monospaced: true)
        }

        FieldGroup(title: String(localized: "Identity")) {
            Field(String(localized: "Source id"), source.id.uuidString, monospaced: true)
        }
    }

    // MARK: Usage

    /// Every reel slot in the package that references this id.
    ///
    /// The question a versioning tool is actually asked — "is this the file
    /// CPL 3 is using?" — and previously answerable only by reading every
    /// reel's slot by hand.
    @ViewBuilder
    private func usage(of id: UUID) -> some View {
        let uses = usages(of: id)
        FieldGroup(title: String(localized: "Used in")) {
            if uses.isEmpty {
                Text("Not on any reel yet.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(uses, id: \.self) { use in
                    Text(use).font(.callout)
                }
            }
        }
    }

    private func usages(of id: UUID) -> [String] {
        let asset = store.project.assetPool.asset(id: id)
        var result: [String] = []
        for composition in store.project.compositions {
            let title = composition.title.isEmpty
                ? String(localized: "Untitled CPL") : composition.title
            for (index, reel) in composition.reels.enumerated() {
                for (kind, ref) in [(DCPAssetKind.picture, reel.picture),
                                    (.sound, reel.sound),
                                    (.subtitle, reel.subtitle)] {
                    guard let ref else { continue }
                    // Three ways a reel can name the same thing: the project
                    // track id, the MXF-internal asset UUID, or the file path.
                    let matches = ref.sourceTrackID == id
                        || (asset?.assetUUID != nil && ref.uuid == asset?.assetUUID)
                        || (asset != nil && ref.filePath == asset?.path)
                    if matches {
                        result.append("\(title) · " + String(localized: "Reel \(index + 1)")
                                      + " · \(kindLabel(kind))")
                    }
                }
            }
        }
        return result
    }

    // MARK: File actions

    @ViewBuilder
    private func fileActions(path: String) -> some View {
        HStack(spacing: 8) {
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            }
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(path, forType: .string)
            }
            Spacer()
        }
        .controlSize(.small)
        .disabled(path.isEmpty)
    }

    // MARK: Probe

    @ViewBuilder
    private func probeSection(_ asset: DCPPoolAsset) -> some View {
        let isMXF = URL(fileURLWithPath: asset.path).pathExtension.lowercased() == "mxf"
        if isMXF {
            FieldGroup(title: String(localized: "Essence descriptor")) {
                if let dump = probeDump {
                    // Verbatim, selectable: this is the tool's own output, and
                    // paraphrasing it would make it useless for the case it
                    // exists for — comparing against another tool's reading.
                    Text(dump)
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if let probeError {
                    Label(probeError, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                        .textSelection(.enabled)
                } else {
                    HStack(spacing: 8) {
                        Button("Read Descriptor…") { probe(asset) }
                            .controlSize(.small)
                            .disabled(isProbing)
                        if isProbing { ProgressView().controlSize(.small) }
                        Spacer()
                    }
                }
            }
        }
    }

    private func probe(_ asset: DCPPoolAsset) {
        isProbing = true
        probeError = nil
        let url = URL(fileURLWithPath: asset.path)
        Task { @MainActor in
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try MXFProbe.probe(url: url)
                }.value
                probeDump = result.rawOutput.isEmpty
                    ? String(localized: "The probe returned no descriptor text.")
                    : result.rawOutput
            } catch {
                probeError = error.localizedDescription
            }
            isProbing = false
        }
    }

    // MARK: Labels

    private func kindLabel(_ kind: DCPAssetKind) -> String {
        switch kind {
        case .picture: return String(localized: "Picture")
        case .sound: return String(localized: "Sound")
        case .subtitle: return String(localized: "Subtitle")
        }
    }

    private func symbol(for kind: DCPAssetKind) -> String {
        switch kind {
        case .picture: return "film"
        case .sound: return "waveform"
        case .subtitle: return "text.bubble"
        }
    }

    private func colour(for kind: DCPAssetKind) -> Color {
        switch kind {
        case .picture: return DCPPalette.picture
        case .sound: return DCPPalette.sound
        case .subtitle: return DCPPalette.subtitle
        }
    }

    private func sourceKindLabel(_ source: DCPSubtitleSource) -> String {
        source.origin.isPassthrough
            ? String(localized: "Carried through from the imported package")
            : String(localized: "Editable project track")
    }

    private func bindingLabel(_ binding: DCPSubtitleSource.Binding) -> String {
        switch binding {
        case .compositionTime:
            return String(localized: "Composition time")
        case .reelLocal(let compositionID, let index):
            let title = store.project.compositions
                .first { $0.uuid == compositionID }?.title
            let name = (title?.isEmpty == false) ? title! : String(localized: "Untitled CPL")
            return String(localized: "Reel \(index + 1) of \(name) (reel-local)")
        }
    }

    private func fileStatus(_ path: String) -> String {
        FileManager.default.fileExists(atPath: path)
            ? String(localized: "Present")
            : String(localized: "Missing — the file has moved or been deleted")
    }

    private func fileSize(_ path: String) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let bytes = attributes[.size] as? Int64 else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

// MARK: - Field layout

/// A titled block of label/value rows. Its own type so every group in the tab
/// lines its labels up the same way.
private struct FieldGroup<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text(title).font(.headline)
        }
    }
}

/// One label/value row. Values are selectable throughout: a UUID or a path
/// that cannot be copied out is a UUID you have to retype.
private struct Field: View {
    let label: String
    let value: String
    var monospaced = false
    var wraps = false

    init(_ label: String, _ value: String, monospaced: Bool = false, wraps: Bool = false) {
        self.label = label
        self.value = value
        self.monospaced = monospaced
        self.wraps = wraps
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 116, alignment: .leading)
            Text(value)
                .font(monospaced ? .system(.caption, design: .monospaced) : .callout)
                .textSelection(.enabled)
                .lineLimit(wraps ? nil : 2)
                .truncationMode(.middle)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}
