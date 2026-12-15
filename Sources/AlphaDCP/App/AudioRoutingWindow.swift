import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubVideo
import AlphaDCPKit

// MARK: - The routing window
//
// Which channel of the package is heard on which output, for the Mac's
// interface and for the SDI output, as a matrix: rows are the package's
// channels, columns the destination's outputs. A crosspoint is on at 0 dB, off,
// or at a gain (right-click). Presets come with the app or are saved here, and
// travel between machines as a file.
//
// Its own resizable window rather than a Settings pane: sixteen by sixteen
// crosspoints need the room, and the routing is changed while listening, with
// the main window beside it.

struct AudioRoutingWindow: View {
    @ObservedObject var model: AlphaDCPModel
    @ObservedObject var deckLink: DeckLinkOutputController
    @ObservedObject private var routing = DCPAudioRoutingSettings.shared
    @ObservedObject private var monitoring = DCPMonitoringSettings.shared
    @State private var target: Target = .mac
    @State private var devices: [AudioOutputDevices.Device] = []
    @State private var naming: Naming?
    @State private var nameDraft = ""
    @State private var message: String?

    enum Target: Hashable { case mac, sdi }

    private enum Naming: Identifiable {
        case saveAs, rename(AudioRoutingPreset)
        var id: String {
            switch self {
            case .saveAs: return "saveAs"
            case .rename(let p): return "rename-\(p.id)"
            }
        }
    }

    // MARK: What is being edited

    private var destination: DCPAudioRoutingSettings.Destination {
        target == .mac ? model.macRoutingDestination : .sdi
    }

    private var outputs: Int {
        target == .mac ? model.macOutputChannelCount : routing.sdiChannels
    }

    /// The package's channels: the one playing, or the layout chosen, or a
    /// 5.1 with its accessibility pair when nothing is open.
    private var sourceChannels: Int {
        model.playingPackageChannels ?? routing.packageLayout?.channelCount ?? 8
    }

    private var inputLayout: DCPChannelLayout { routing.packageLayout(channelCount: sourceChannels) }

    private var matrix: AudioRoutingMatrix {
        routing.matrix(for: destination, outputs: outputs, sourceChannels: sourceChannels)
    }

    private var macDevice: AudioOutputDevices.Device? {
        let uid = model.availableOutputUID ?? AudioOutputDevices.defaultOutputUID()
        return devices.first { $0.id == uid }
    }

    private var outputLabels: [String] {
        (0..<outputs).map { index in
            // The interface's own name for the output, when it has one that
            // says more than its number ("Speaker L", "Main 3").
            if target == .mac, let names = macDevice?.channelNames, index < names.count {
                let name = names[index].trimmingCharacters(in: .whitespaces)
                if !name.isEmpty, name != String(index + 1) { return name }
            }
            if outputs == 2 { return index == 0 ? "L" : "R" }
            return ""
        }
    }

    private var sourceRows: [(label: String, isProgramme: Bool)] {
        (1...max(1, sourceChannels)).map { channel in
            let role = inputLayout.role(ofChannel: channel)
            return ("\(channel)  \(role.label)", role.isProgramme)
        }
    }

    // MARK: Body

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Destination", selection: $target) {
                Text("This Mac — \(macDevice?.name ?? String(localized: "System default"))").tag(Target.mac)
                Text("SDI — Blackmagic").tag(Target.sdi)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            RoutingSoloBanner(solo: model.monitorSolo,
                              labels: AudioMeterBridge.sourceLabels(channelCount: sourceChannels,
                                                                    layout: inputLayout))

            destinationRow
            presetRow
            Divider()
            ScrollView([.horizontal, .vertical]) {
                AudioRoutingGrid(matrix: matrix,
                                 sources: sourceRows,
                                 outputLabels: outputLabels,
                                 availableSources: model.playingPackageChannels) { edited in
                    routing.edit(edited, for: destination)
                }
                .padding(.vertical, 4)
            }
            Divider()
            footer
        }
        .padding(16)
        .frame(minWidth: 640, minHeight: 520)
        .onAppear(perform: reloadDevices)
        .alert(naming.map(namingTitle) ?? "", isPresented: Binding(
            get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField("Name", text: $nameDraft)
            Button("Cancel", role: .cancel) { naming = nil }
            Button("Save") { commitName() }
        }
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) { message = nil }
        }
    }

    @ViewBuilder
    private var destinationRow: some View {
        HStack(spacing: 16) {
            if target == .mac {
                Picker("Output device", selection: Binding(
                    get: { monitoring.audioOutputDeviceUID ?? "" },
                    set: {
                        monitoring.audioOutputDeviceUID = $0.isEmpty ? nil : $0
                        model.applyAudioOutputDevice()
                    })) {
                    Text("System default").tag("")
                    ForEach(devices) { device in
                        Text("\(device.name) — \(String(device.outputChannels)) ch").tag(device.id)
                    }
                }
                .frame(maxWidth: 380)
                Button("Refresh Devices", action: reloadDevices)
            } else {
                Picker("SDI channels", selection: $routing.sdiChannels) {
                    Text(verbatim: "2").tag(2)
                    Text(verbatim: "8").tag(8)
                    Text(verbatim: "16").tag(16)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 260)
                if !deckLink.embedAudio {
                    Text("Embed Audio is off in the Video Output menu: the card carries no sound.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
        }
    }

    private var presetRow: some View {
        HStack(spacing: 10) {
            Picker("Preset", selection: Binding(
                get: { routing.selectedPreset(for: destination).id },
                set: { id in if let preset = routing.preset(id: id) { routing.select(preset, for: destination) } })) {
                ForEach(AudioRoutingPreset.builtIns) { Text($0.name).tag($0.id) }
                if !routing.userPresets.isEmpty {
                    Divider()
                    ForEach(routing.userPresets) { Text($0.name).tag($0.id) }
                }
            }
            .frame(maxWidth: 380)
            if routing.isModified(destination) {
                Text("Modified").font(.caption).foregroundStyle(.orange)
                Button("Revert") { routing.revert(destination) }
            }
            Spacer()
            Button("Save as Preset…") {
                nameDraft = ""
                naming = .saveAs
            }
            Menu {
                let selected = routing.selectedPreset(for: destination)
                Button("Update “\(selected.name)”") {
                    routing.updateSelectedPreset(from: matrix, for: destination)
                }
                .disabled(selected.builtIn != nil || !routing.isModified(destination))
                Button("Rename “\(selected.name)”…") {
                    nameDraft = selected.name
                    naming = .rename(selected)
                }
                .disabled(selected.builtIn != nil)
                Button("Delete “\(selected.name)”") { routing.delete(selected) }
                    .disabled(selected.builtIn != nil)
                Divider()
                Button("Export Presets…", action: exportPresets)
                    .disabled(routing.userPresets.isEmpty)
                Button("Import Presets…", action: importPresets)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 16) {
                Picker("Package channels", selection: Binding(
                    get: { routing.packageLayout?.name ?? "" },
                    set: { name in
                        routing.packageLayout = DCPChannelLayout.inputPresets.first { $0.name == name }
                    })) {
                    Text("Automatic").tag("")
                    ForEach(DCPChannelLayout.inputPresets) { Text($0.name).tag($0.name) }
                }
                .frame(maxWidth: 320)
                HStack {
                    Text("Monitor trim")
                    Slider(value: $monitoring.monitorGainDB, in: -20...20, step: 0.5)
                        .frame(width: 140)
                    Text(String(format: "%+.1f dB", monitoring.monitorGainDB))
                        .font(.system(.caption, design: .monospaced))
                }
            }
            Text(footnote)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            let silent = unheardProgramme
            if !silent.isEmpty {
                Text("Not heard on this output: \(silent.joined(separator: ", ")).")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var footnote: String {
        if target == .sdi {
            return String(localized: "Click a crosspoint to route a package channel to an output at 0 dB, again to remove it; right-click for a gain. The trim applies to this Mac's output only.")
        }
        return String(localized: "Click a crosspoint to route a package channel to an output at 0 dB, again to remove it; right-click for a gain. Changes are heard at once. The routing is kept for each interface.")
    }

    /// Programme channels the package has that reach no output.
    private var unheardProgramme: [String] {
        let available = model.playingPackageChannels ?? sourceChannels
        return matrix.unroutedSources(of: available).compactMap { index in
            let role = inputLayout.role(ofChannel: index + 1)
            // A fold to two speakers leaves the LFE out by design (ITU-R BS.775).
            if role == .lfe, outputs <= 2 { return nil }
            return role.isProgramme ? "\(index + 1) \(role.label)" : nil
        }
    }

    // MARK: Actions

    private func reloadDevices() {
        devices = AudioOutputDevices.outputs()
    }

    private func namingTitle(_ naming: Naming) -> String {
        switch naming {
        case .saveAs: return String(localized: "Save the routing as a preset")
        case .rename: return String(localized: "Rename the preset")
        }
    }

    private func commitName() {
        switch naming {
        case .saveAs?: routing.saveAsPreset(named: nameDraft, from: matrix, for: destination)
        case .rename(let preset)?: routing.rename(preset, to: nameDraft)
        case nil: break
        }
        naming = nil
    }

    private static var fileType: UTType {
        UTType(filenameExtension: AudioRoutingPresetFile.fileExtension, conformingTo: .json) ?? .json
    }

    private func exportPresets() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [Self.fileType]
        panel.nameFieldStringValue = String(localized: "Audio routing presets") + "." + AudioRoutingPresetFile.fileExtension
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try routing.exportPresets(routing.userPresets).write(to: url, options: .atomic)
        } catch {
            message = error.localizedDescription
        }
    }

    private func importPresets() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [Self.fileType, .json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            // A preset file is a few kilobytes; anything far larger is not one.
            let size = (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size < 2_000_000 else {
                message = String(localized: "This file is too large to be a routing preset file.")
                return
            }
            let added = try routing.importPresets(from: Data(contentsOf: url))
            message = added.isEmpty
                ? String(localized: "No routing presets were found in this file.")
                : String(localized: "\(added.count) preset(s) imported.")
        } catch {
            message = String(localized: "This file is not a routing preset file.")
        }
    }
}

// MARK: - The matrix

struct AudioRoutingGrid: View {
    let matrix: AudioRoutingMatrix
    let sources: [(label: String, isProgramme: Bool)]
    let outputLabels: [String]
    /// How many channels the playing package has; rows past it are dimmed.
    let availableSources: Int?
    let onChange: (AudioRoutingMatrix) -> Void

    private static let gains: [Double] = [0, -3, -6, -10, -20]

    var body: some View {
        Grid(alignment: .center, horizontalSpacing: 3, verticalSpacing: 3) {
            GridRow {
                Text("Package ↓  Output →")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .gridColumnAlignment(.leading)
                ForEach(outputLabels.indices, id: \.self) { output in
                    header(output)
                }
            }
            ForEach(sources.indices, id: \.self) { source in
                GridRow {
                    Text(verbatim: sources[source].label)
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(sources[source].isProgramme ? .primary : .secondary)
                        .frame(minWidth: 80, alignment: .leading)
                        .opacity(isAvailable(source) ? 1 : 0.4)
                    ForEach(outputLabels.indices, id: \.self) { output in
                        cell(source: source, output: output)
                    }
                }
            }
        }
    }

    private func isAvailable(_ source: Int) -> Bool {
        availableSources.map { source < $0 } ?? true
    }

    private func header(_ output: Int) -> some View {
        let muted = matrix.mutedOutputs.contains(output)
        return VStack(spacing: 2) {
            Text(verbatim: "\(output + 1)")
                .font(.caption.monospacedDigit().bold())
            Text(verbatim: outputLabels[output].isEmpty ? " " : outputLabels[output])
                .font(.system(size: 9))
                .lineLimit(1)
                .frame(width: 30)
                .help(Text(verbatim: outputLabels[output]))
            Button {
                var edited = matrix
                if muted { edited.mutedOutputs.remove(output) } else { edited.mutedOutputs.insert(output) }
                onChange(edited)
            } label: {
                Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2")
                    .foregroundStyle(muted ? .orange : .secondary)
            }
            .buttonStyle(.plain)
            .help(Text(muted ? String(localized: "Unmute output \(output + 1)") : String(localized: "Mute output \(output + 1)")))
            .accessibilityLabel(Text(muted ? String(localized: "Unmute output \(output + 1)") : String(localized: "Mute output \(output + 1)")))
        }
    }

    private func cell(source: Int, output: Int) -> some View {
        let dB = matrix.gainDB(output: output, source: source)
        let muted = matrix.mutedOutputs.contains(output)
        let gainText = dB.map { $0 > -0.05 ? "0 dB" : String(format: "%.0f dB", $0) }
        return Button {
            var edited = matrix
            edited.setGainDB(dB == nil ? 0 : nil, output: output, source: source)
            onChange(edited)
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 4)
                    .fill(dB == nil ? Color.secondary.opacity(0.13)
                          : Color.accentColor.opacity((dB ?? 0) > -0.05 ? 1 : 0.55))
                if let dB, dB <= -0.05 {
                    Text(verbatim: String(format: "%.0f", dB))
                        .font(.system(size: 9).monospacedDigit())
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 30, height: 24)
            .opacity(muted ? 0.35 : (isAvailable(source) ? 1 : 0.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Text(verbatim: "\(sources[source].label) → \(output + 1)\(outputLabels[output].isEmpty ? "" : " " + outputLabels[output])\(gainText.map { ": \($0)" } ?? "")"))
        .accessibilityLabel(Text(verbatim: "\(sources[source].label) → \(output + 1)"))
        .accessibilityValue(Text(gainText ?? String(localized: "Off")))
        .contextMenu {
            ForEach(Self.gains, id: \.self) { gain in
                Button(String(format: "%+.0f dB", gain)) {
                    var edited = matrix
                    edited.setGainDB(gain, output: output, source: source)
                    onChange(edited)
                }
            }
            Divider()
            Button("Off") {
                var edited = matrix
                edited.setGainDB(nil, output: output, source: source)
                onChange(edited)
            }
            Button("Only This Source on Output \(output + 1)") {
                var edited = matrix
                edited.clear(output: output)
                edited.setGainDB(dB ?? 0, output: output, source: source)
                onChange(edited)
            }
        }
    }
}

/// One line while a solo is on, with the meters' own clear control: an
/// operator editing crosspoints while soloed would otherwise misjudge what
/// the routing does by what they hear (#27). Observes the solo alone.
private struct RoutingSoloBanner: View {
    @ObservedObject var solo: MonitorSolo
    let labels: [String]

    var body: some View {
        if solo.isActive {
            let applied = solo.listening.isApplied
            HStack(spacing: 8) {
                Image(systemName: "s.square.fill")
                    .foregroundStyle(applied ? Theme.warning : Theme.text2)
                Text(verbatim: applied
                     ? String(localized: "Solo on \(names): only the soloed channels are heard, not this whole routing.")
                     : String(localized: "Solo · not applied"))
                    .font(.callout)
                    .foregroundStyle(Theme.text1)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("Clear Solo") { solo.clear() }
                    .controlSize(.small)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill((applied ? Theme.warning : Theme.text2).opacity(0.12)))
            .overlay(RoundedRectangle(cornerRadius: 6)
                .strokeBorder(applied ? Theme.warning : Theme.text2, lineWidth: 1))
        }
    }

    private var names: String {
        solo.channels.sorted()
            .map { $0 < labels.count ? labels[$0] : "\($0 + 1)" }
            .joined(separator: ", ")
    }
}
