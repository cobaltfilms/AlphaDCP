import SwiftUI
import AppKit
import AlphaSubCore
import AlphaSubUI
import AlphaSubDCPRead
import AlphaDCPKit
import AlphaSubColor

// MARK: - AlphaDCP Preferences
//
// Reached with ⌘, like any Mac app. Three things live here and nothing else:
// the interface language, and how picture and sound are *monitored*.
//
// The dividing line is deliberate and worth stating, because it is the one
// that keeps this window safe: **nothing in Preferences changes what gets
// written into a package.** Monitoring is what the operator sees and hears
// while checking; package settings belong to the project, so that reopening
// last month's job cannot produce a different DCP because someone moved a
// preference in between. Anything that would alter an export goes in the
// export dialog or the project, never here.

struct AlphaDCPPreferencesView: View {
    @ObservedObject var model: AlphaDCPModel
    @ObservedObject var updater: UpdateManager
    @ObservedObject private var monitoring = DCPMonitoringSettings.shared
    @State private var selection: Tab = .general

    enum Tab: Hashable { case general, metadata, language, video, audio, updates }

    var body: some View {
        TabView(selection: $selection) {
            GeneralPreferences()
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(Tab.general)
            MetadataDefaultsPreferences()
                .tabItem { Label("Metadata", systemImage: "list.bullet.rectangle") }
                .tag(Tab.metadata)
            LanguagePreferences()
                .tabItem { Label("Language", systemImage: "character.bubble") }
                .tag(Tab.language)
            VideoMonitoringPreferences(model: model, monitoring: monitoring)
                .tabItem { Label("Video", systemImage: "tv") }
                .tag(Tab.video)
            AudioMonitoringPreferences(model: model, monitoring: monitoring)
                .tabItem { Label("Audio", systemImage: "hifispeaker") }
                .tag(Tab.audio)
            UpdatePreferences(updater: updater)
                .tabItem { Label("Updates", systemImage: "arrow.down.circle") }
                .tag(Tab.updates)
        }
        .frame(width: 580, height: 500)
    }
}

// MARK: - General

/// Home at launch, and the recent list behind it.
private struct GeneralPreferences: View {
    @AppStorage(HomeView.showAtLaunchKey) private var showHome = true
    @ObservedObject private var recents = RecentProjects.shared
    @AppStorage(InterfaceAppearance.key) private var interfaceAppearance: String = InterfaceAppearance.system.rawValue

    var body: some View {
        Form {
            Section {
                Picker("Appearance", selection: $interfaceAppearance) {
                    ForEach(InterfaceAppearance.allCases) { mode in
                        Text(verbatim: mode.title).tag(mode.rawValue)
                    }
                }
                .onChange(of: interfaceAppearance) { _, raw in
                    (InterfaceAppearance(rawValue: raw) ?? .system).apply()
                }
                Text("The panes, lists, inspectors and sheets follow this choice. The player and the timeline stay dark, because the picture and the waveforms are judged on dark.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Show Home when AlphaDCP starts", isOn: $showHome)
                Text("Home offers the ways in and your recent projects. With it off, AlphaDCP opens straight into an untitled project; Home stays in the Window menu.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                LabeledContent("Recent projects") {
                    HStack {
                        Text(verbatim: "\(recents.entries.count)")
                            .foregroundStyle(.secondary)
                        Button("Clear") { recents.clear() }
                            .disabled(recents.entries.isEmpty)
                    }
                }
                Text("Find Project (⌘⇧K) searches them, and every AlphaDCP project Spotlight finds on this Mac. Reopen Last Project is ⌘⌥⇧K.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            CachesSection()
        }
        .formStyle(.grouped)
    }
}

/// The sound previews of linked sources and the sound read out of DCPs, with
/// their size and a way to empty them (`ExportScratch.clearCaches`). They are
/// also trimmed on their own at launch; this is for a disk that is full now.
private struct CachesSection: View {
    @State private var bytes: Int64?
    @State private var clearing = false
    @State private var confirming = false
    @State private var freed: Int64?

    var body: some View {
        Section {
            LabeledContent("Caches") {
                HStack {
                    if let bytes {
                        Text(verbatim: Self.format(bytes))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    } else {
                        Text("Measuring…")
                            .foregroundStyle(.secondary)
                    }
                    if clearing {
                        ProgressView().controlSize(.small)
                    }
                    Button("Clear Caches…") { confirming = true }
                        .disabled(clearing || bytes == 0)
                }
            }
            Text("Sound previews of linked sources and the sound read out of DCPs, kept so playback starts at once. AlphaDCP removes what has not been used for two weeks and keeps them under 15 GB. Clearing them costs the next play a wait, never a project.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let freed {
                Text("\(Self.format(freed)) freed.")
                    .font(.caption)
            }
        }
        .task { await measure() }
        .confirmationDialog("Clear the caches?", isPresented: $confirming) {
            Button("Clear Caches", role: .destructive) { Task { await clear() } }
        } message: {
            Text("Everything is made again when it is next needed: the next play of each project waits while its sound is prepared.")
        }
    }

    private func measure() async {
        bytes = await Task.detached(priority: .utility) { ExportScratch.cacheSize() }.value
    }

    private func clear() async {
        clearing = true
        freed = await Task.detached(priority: .userInitiated) { ExportScratch.clearCaches() }.value
        clearing = false
        await measure()
    }

    private static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

// MARK: - Metadata defaults

/// What a new project's composition metadata starts with — see
/// `DCPMetadataDefaults`. Not an export setting: nothing here changes a
/// project that already exists, which is why it may live in Settings at all.
private struct MetadataDefaultsPreferences: View {
    @AppStorage(DCPMetadataDefaults.Key.contentKind) private var contentKind = "feature"
    @AppStorage(DCPMetadataDefaults.Key.facility) private var facility = ""
    @AppStorage(DCPMetadataDefaults.Key.distributor) private var distributor = ""
    @AppStorage(DCPMetadataDefaults.Key.chain) private var chain = ""
    @AppStorage(DCPMetadataDefaults.Key.releaseTerritory) private var territory = ""
    @AppStorage(DCPMetadataDefaults.Key.luminance) private var luminance = ""

    /// The kinds a new project is most often made for; the Metadata tab
    /// offers the whole ST 429-7 list.
    private static let kinds: [(value: String, label: LocalizedStringKey)] = [
        ("feature", "Feature"), ("trailer", "Trailer"), ("teaser", "Teaser"),
        ("short", "Short"), ("advertisement", "Advertisement"),
        ("psa", "Public service announcement"), ("policy", "Policy"),
        ("rating", "Rating"), ("transitional", "Transitional"), ("test", "Test"),
    ]

    var body: some View {
        Form {
            Section {
                Picker("Content kind", selection: $contentKind) {
                    ForEach(Self.kinds, id: \.value) { kind in
                        Text(kind.label).tag(kind.value)
                    }
                }
                TextField("Facility", text: $facility, prompt: Text("Not specified"))
                TextField("Distributor", text: $distributor, prompt: Text("Not specified"))
                TextField("Chain", text: $chain, prompt: Text("Not specified"))
                TextField("Release territory", text: $territory, prompt: Text("e.g. BE, FR, INT"))
                TextField("Luminance (foot-lamberts)", text: $luminance, prompt: Text(verbatim: "14"))
            } header: {
                Text("New project metadata")
            } footer: {
                Text("A new project's Metadata tab starts with these values. A field left empty here is left out of the CPL, as SMPTE RDD 52 asks for a value that is not known. An imported DCP keeps what its own CPL declares, and a project already open only takes them when you choose “Fill Empty Fields from Defaults” in its Metadata tab.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Updates
//
// The channel switch is simpler here than in AlphaSUB, which has to warn that
// leaving beta disables the AI tools a project's cues were made with. AlphaDCP
// has no such cliff: the channels differ in how finished the build is, not in
// what a project can contain.

private struct UpdatePreferences: View {
    @ObservedObject var updater: UpdateManager

    var body: some View {
        Form {
            Section {
                Picker("Update channel:", selection: Binding(
                    get: { UpdateChannel.current },
                    set: { UpdateChannel.current = $0 }
                )) {
                    ForEach(UpdateChannel.allCases) { channel in
                        Text(channel.label).tag(channel)
                    }
                }
                .pickerStyle(.segmented)

                LabeledContent("Installed version:") {
                    Text(updater.currentVersion).monospacedDigit()
                }

                Button("Check for Updates…") { updater.check(userInitiated: true) }
            } header: {
                Text("Updates").font(.headline)
            } footer: {
                Text("Stable is the recommended channel. Beta gets new features first, while they are still being tested.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

// MARK: - Language

private struct LanguagePreferences: View {
    @AppStorage("alphadcp.languageTouched") private var touched = false
    @State private var language = InterfaceLanguage.current
    @State private var needsRelaunch = false

    var body: some View {
        Form {
            Section {
                Picker("Interface language", selection: $language) {
                    ForEach(InterfaceLanguage.allCases) { option in
                        Text(option.displayName).tag(option)
                    }
                }
                .onChange(of: language) { newValue in
                    guard newValue != InterfaceLanguage.current else { return }
                    newValue.apply()
                    touched = true
                    needsRelaunch = true
                }

                if needsRelaunch {
                    HStack {
                        Text("Relaunch to apply the new language.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Relaunch") { relaunch() }
                    }
                }
            } header: {
                Text("Interface").font(.headline)
            } footer: {
                // Worth saying: the override is the standard AppleLanguages
                // one, so it moves the menu bar too, and AppKit only reads it
                // at launch — a picker that appeared to do nothing until the
                // next launch would read as broken.
                Text("Changes the language of the whole interface, including the menu bar. English, French, German, Dutch, Spanish, Portuguese and Italian are available. AlphaSUB and AlphaDCP share this setting.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                LabeledContent("User Guide") {
                    Text(guideLanguageName)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Documentation").font(.headline)
            } footer: {
                Text("The bundled guide follows the interface language, falling back to English where a translation is not yet available.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var guideLanguageName: String {
        let code = InterfaceLanguage.resolvedLanguageCode
        return InterfaceLanguage(rawValue: code)?.displayName ?? "English"
    }

    /// Same relaunch AlphaSUB uses: `open -n` a detached copy, then quit.
    private func relaunch() {
        let url = Bundle.main.bundleURL
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-n", url.path]
        try? task.run()
        NSApp.terminate(nil)
    }
}

// MARK: - Video monitoring

private struct VideoMonitoringPreferences: View {
    @ObservedObject var model: AlphaDCPModel
    @ObservedObject var monitoring: DCPMonitoringSettings
    @State private var screens: [ScreenChoice] = []

    struct ScreenChoice: Identifiable, Hashable {
        let id: String
        let name: String
    }

    /// Explicit names: "Rec.709" alone is ambiguous between three different
    /// pictures over the same primaries.
    static func colorSpaceName(_ space: ColorSpace) -> String {
        switch space {
        case .sRGB:          return String(localized: "sRGB (web)")
        case .rec709:        return String(localized: "Rec.709 / BT.1886 (broadcast, gamma 2.4)")
        case .rec709Gamma22: return String(localized: "Rec.709 gamma 2.2 (consumer monitor)")
        case .dciP3:         return String(localized: "DCI P3 (theatrical, gamma 2.6)")
        case .p3D65:         return String(localized: "Display P3 (P3-D65, sRGB curve)")
        case .p3D65Gamma26:  return String(localized: "P3-D65 (mastering, gamma 2.6)")
        case .dcdmXYZ:       return String(localized: "DCDM X'Y'Z' (SMPTE ST 428-1)")
        }
    }

    var body: some View {
        Form {
            Section {
                Toggle("Apple color management", isOn: $monitoring.colorManagedVideo)
                Picker("Monitoring color space", selection: $monitoring.monitoringColorSpace) {
                    ForEach(ColorSpace.displayTargets, id: \.self) { space in
                        Text(Self.colorSpaceName(space)).tag(space)
                    }
                }
                Picker("White point adaptation", selection: $monitoring.monitoringAdaptation) {
                    Text(verbatim: "Bradford").tag(ChromaticAdaptation.bradford)
                    Text(verbatim: "Von Kries").tag(ChromaticAdaptation.vonKries)
                    Text("None (direct matrix)").tag(ChromaticAdaptation.none)
                }
                Picker("Video range", selection: $monitoring.videoRange) {
                    Text("Full range (0–255)").tag(ColorRange.full)
                    Text("Video / legal range (16–235)").tag(ColorRange.limited)
                }
            } header: {
                Text("Picture").font(.headline)
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
Text("Color management is on by default: decoded XYZ is converted through ColorSync for the display in front of you. Turn it off only to see the unmanaged look of a player that ignores display profiles. DCP picture is SDR, so AlphaDCP never requests HDR for it.")
Text("The monitoring color space is what the DCP's X'Y'Z' is decoded into. Rec.709 suits an ordinary monitor; choose DCI P3 for a calibrated projector or reference display — that is also the conversion that alters the picture least, since it shares the DCP's white point.")
Text("Video range is the code-value window the picture is encoded into. Full range uses all 256 levels and is right for judging a package on a computer display. Video (legal) range maps black to 16 and white to 235, which is what an SDI monitor or a broadcast chain expects — pick it when comparing this picture against such a device, or blacks will look crushed and highlights clipped in the display rather than the package.")
Text("White point adaptation has to match how the package was made, because a DCP does not record it. Bradford suits a package whose white is DCI white: one made with Bradford, or graded on a cinema projector. Choose None for a package made without adaptation, whose white is still D65 — played with Bradford it looks magenta-blue. With DCI P3 as the monitoring space the choice changes nothing.")
Text("All four apply to the picture on screen straight away.")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Section {
                Picker("Full-screen display", selection: Binding(
                    get: { monitoring.secondDisplayUUID ?? "" },
                    set: { monitoring.secondDisplayUUID = $0.isEmpty ? nil : $0 })) {
                    Text("Ask each time").tag("")
                    ForEach(screens) { screen in
                        Text(screen.name).tag(screen.id)
                    }
                }
                Toggle("Keep the main window playing when the picture is detached",
                       isOn: $monitoring.keepMainPlayerLive)
                Button("Refresh Displays") { reloadScreens() }
            } header: {
                Text("Displays").font(.headline)
            } footer: {
                Text("Which screen full-screen playback goes to. “Keep the main window playing” draws the picture in both places at once — useful for spotting with a projector, and worth turning off on a slower Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: reloadScreens)
    }

    private func reloadScreens() {
        screens = NSScreen.screens.map { screen in
            let size = screen.frame.size
            let name = "\(screen.localizedName) — \(Int(size.width))×\(Int(size.height))"
            return ScreenChoice(id: DCPPlayerWindows.identifier(for: screen), name: name)
        }
    }

}

// MARK: - Audio monitoring

private struct AudioMonitoringPreferences: View {
    @ObservedObject var model: AlphaDCPModel
    @ObservedObject var monitoring: DCPMonitoringSettings
    @ObservedObject private var routing = DCPAudioRoutingSettings.shared
    @Environment(\.openWindow) private var openWindow
    @State private var devices: [AudioDevice] = []

    private func routingSummary(_ destination: DCPAudioRoutingSettings.Destination) -> some View {
        let name = routing.selectedPreset(for: destination).name
        return Text(routing.isModified(destination) ? String(localized: "\(name) (modified)") : name)
            .foregroundStyle(.secondary)
    }

    struct AudioDevice: Identifiable, Hashable {
        let id: String
        let name: String
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("This Mac") {
                    routingSummary(model.macRoutingDestination)
                }
                LabeledContent("SDI") {
                    routingSummary(.sdi)
                }
                Button("Open Audio Routing…") { openWindow(id: AlphaDCPApp.audioRoutingWindowID) }
                HStack {
                    Text("Monitor trim")
                    Slider(value: $monitoring.monitorGainDB, in: -20...20, step: 0.5)
                    Text(String(format: "%+.1f dB", monitoring.monitorGainDB))
                        .font(.system(.caption, design: .monospaced))
                        .frame(width: 62, alignment: .trailing)
                }
            } header: {
                Text("Routing").font(.headline)
            } footer: {
                Text("Which channel of the package is heard on which output — every output of the interface, and of the Blackmagic card over SDI. A stereo downmix is one of the presets. The trim affects this Mac's playback only and is never written into a package.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker("Output device", selection: Binding(
                    get: { monitoring.audioOutputDeviceUID ?? "" },
                    set: {
                        monitoring.audioOutputDeviceUID = $0.isEmpty ? nil : $0
                        model.applyAudioOutputDevice()
                    })) {
                    Text("System default").tag("")
                    ForEach(devices) { device in
                        Text(device.name).tag(device.id)
                    }
                }
                Button("Refresh Devices") { reloadDevices() }
            } header: {
                Text("Output").font(.headline)
            } footer: {
                Text("Where monitoring audio is played. Choose your interface here to keep DCP monitoring off the built-in speakers without changing the whole system's output.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        }
        .formStyle(.grouped)
        .onAppear(perform: reloadDevices)
    }

    /// Enumeration lives in the Kit, where it is tested — the failure that
    /// matters is offering an input-only interface, which produces silence
    /// with no error to explain it.
    private func reloadDevices() {
        devices = DCPAudioDevices.outputs().map {
            AudioDevice(id: $0.id, name: $0.name)
        }
    }
}
