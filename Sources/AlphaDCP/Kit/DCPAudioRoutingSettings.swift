import Foundation
import Combine
import AlphaSubCore
import AlphaSubDCPRead

// MARK: - Which package channel is heard where
//
// One routing per DESTINATION — the Mac's output on a given interface, and the
// SDI output of the Blackmagic card — because a room is wired per output: the
// same Mac plays a stereo fold on its speakers and a discrete 5.1 into a
// projector, and an UltraStudio carrying LFE on 3 does so whatever the
// built-in output is doing.
//
// Each destination has a preset selected and, once a crosspoint has been
// touched, its own edited matrix on top ("modified"). Saving makes the edit a
// preset of its own, with a name, that any destination can use; a file of
// presets carries a room's set-up to another machine.
//
// Replaces the four fixed "Listen to" modes and the SDI-only patch of 1.6.x;
// both are read once, the first time, so nobody's room changes under them.

@MainActor
public final class DCPAudioRoutingSettings: ObservableObject {

    public static let shared = DCPAudioRoutingSettings()

    /// Where a routing applies.
    public enum Destination: Hashable, Sendable {
        /// The Mac's own output on the interface with this UID; nil is the
        /// system's default output.
        case mac(String?)
        /// The Blackmagic card's SDI, carrying the sound embedded.
        case sdi

        var key: String {
            switch self {
            case .mac(let uid): return "mac:" + (uid ?? "default")
            case .sdi: return "sdi"
            }
        }
    }

    /// The preset chosen for a destination, and the edit made on top of it.
    public struct Assignment: Codable, Equatable, Sendable {
        public var presetID: UUID
        /// Non-nil once a crosspoint has been changed by hand.
        public var edited: AudioRoutingMatrix?
    }

    @Published public private(set) var userPresets: [AudioRoutingPreset]
    @Published public private(set) var assignments: [String: Assignment]
    /// What the package's channels are, when the operator has said; nil is
    /// "work it out from the channel count".
    @Published public var packageLayout: DCPChannelLayout? {
        didSet { store(packageLayout, Key.packageLayout) }
    }
    /// How many channels the SDI output carries: 2, 8 or 16 — all Blackmagic
    /// accepts.
    @Published public var sdiChannels: Int {
        didSet {
            let fitted = DCPOutputChannelMap.deckLinkChannelCount(forOutputs: sdiChannels)
            if fitted != sdiChannels { sdiChannels = fitted; return }
            defaults.set(sdiChannels, forKey: Key.sdiChannels)
        }
    }

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        userPresets = Self.decode([AudioRoutingPreset].self, defaults, Key.presets) ?? []
        assignments = Self.decode([String: Assignment].self, defaults, Key.assignments) ?? [:]
        packageLayout = Self.decode(DCPChannelLayout.self, defaults, Key.packageLayout)
        sdiChannels = defaults.object(forKey: Key.sdiChannels) == nil ? 8 : defaults.integer(forKey: Key.sdiChannels)
        if defaults.object(forKey: Key.migrated) == nil {
            migrateFrom1_6()
            defaults.set(true, forKey: Key.migrated)
        }
    }

    private enum Key {
        static let presets = "alphadcp.audioRouting.presets"
        static let assignments = "alphadcp.audioRouting.assignments"
        static let packageLayout = "alphadcp.audioRouting.packageLayout"
        static let sdiChannels = "alphadcp.audioRouting.sdiChannels"
        static let migrated = "alphadcp.audioRouting.migratedFrom1_6"
    }

    // MARK: Presets

    public var allPresets: [AudioRoutingPreset] { AudioRoutingPreset.builtIns + userPresets }

    public func preset(id: UUID) -> AudioRoutingPreset? {
        allPresets.first { $0.id == id }
    }

    /// What a destination starts with: the stereo fold, which is what every
    /// version before this one played.
    public static let defaultPreset = AudioRoutingPreset(builtIn: .stereoDownmix)

    public func selectedPreset(for destination: Destination) -> AudioRoutingPreset {
        assignments[destination.key].flatMap { preset(id: $0.presetID) } ?? Self.defaultPreset
    }

    public func isModified(_ destination: Destination) -> Bool {
        assignments[destination.key]?.edited != nil
    }

    /// The layout to read the package's channels as.
    public func packageLayout(channelCount: Int) -> DCPChannelLayout {
        if let packageLayout, packageLayout.channelCount >= channelCount { return packageLayout }
        return .likely(channelCount: channelCount)
    }

    /// The routing heard at `destination`, which has `outputs` channels, for a
    /// package of `sourceChannels` channels.
    public func matrix(for destination: Destination, outputs: Int, sourceChannels: Int) -> AudioRoutingMatrix {
        let input = packageLayout(channelCount: max(1, sourceChannels))
        if var edited = assignments[destination.key]?.edited {
            edited.resize(outputs: outputs, sources: max(edited.sources, input.channelCount))
            return edited
        }
        return selectedPreset(for: destination).matrix(input: input, outputs: outputs)
    }

    public func select(_ preset: AudioRoutingPreset, for destination: Destination) {
        assignments[destination.key] = Assignment(presetID: preset.id, edited: nil)
        persistAssignments()
    }

    /// A crosspoint, a mute or a swap changed by hand.
    public func edit(_ matrix: AudioRoutingMatrix, for destination: Destination) {
        let presetID = assignments[destination.key]?.presetID ?? Self.defaultPreset.id
        assignments[destination.key] = Assignment(presetID: presetID, edited: matrix)
        persistAssignments()
    }

    /// Back to the selected preset as it was.
    public func revert(_ destination: Destination) {
        guard var assignment = assignments[destination.key] else { return }
        assignment.edited = nil
        assignments[destination.key] = assignment
        persistAssignments()
    }

    /// Saves what `destination` is playing as a new preset, and selects it.
    @discardableResult
    public func saveAsPreset(named name: String, from matrix: AudioRoutingMatrix,
                             for destination: Destination) -> AudioRoutingPreset {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let preset = AudioRoutingPreset(name: trimmed.isEmpty ? String(localized: "Untitled routing") : trimmed,
                                        matrix: matrix)
        userPresets.append(preset)
        persistPresets()
        select(preset, for: destination)
        return preset
    }

    /// Writes the edit back into the saved preset it was made on.
    public func updateSelectedPreset(from matrix: AudioRoutingMatrix, for destination: Destination) {
        let id = selectedPreset(for: destination).id
        guard let index = userPresets.firstIndex(where: { $0.id == id }) else { return }
        userPresets[index].matrix = matrix
        persistPresets()
        // Every destination on this preset now plays the saved version.
        for (key, assignment) in assignments where assignment.presetID == id {
            assignments[key]?.edited = nil
        }
        persistAssignments()
    }

    public func rename(_ preset: AudioRoutingPreset, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = userPresets.firstIndex(where: { $0.id == preset.id }) else { return }
        userPresets[index].name = trimmed
        persistPresets()
    }

    /// A destination that was on it keeps what it was playing, as an edit of
    /// the default — deleting a preset never changes what a room hears.
    public func delete(_ preset: AudioRoutingPreset) {
        guard let index = userPresets.firstIndex(where: { $0.id == preset.id }) else { return }
        let removed = userPresets.remove(at: index)
        for (key, assignment) in assignments where assignment.presetID == removed.id {
            assignments[key] = Assignment(presetID: Self.defaultPreset.id,
                                          edited: assignment.edited ?? removed.matrix)
        }
        persistPresets()
        persistAssignments()
    }

    public func exportPresets(_ presets: [AudioRoutingPreset]) throws -> Data {
        try AudioRoutingPresetFile(presets: presets).encoded()
    }

    /// Adds the presets in a file; names already taken get a number.
    @discardableResult
    public func importPresets(from data: Data) throws -> [AudioRoutingPreset] {
        var imported = try AudioRoutingPresetFile.decode(data)
        var taken = Set(allPresets.map(\.name))
        for index in imported.indices {
            var name = imported[index].name
            var n = 2
            while taken.contains(name) { name = "\(imported[index].name) \(n)"; n += 1 }
            imported[index].name = name
            taken.insert(name)
        }
        userPresets.append(contentsOf: imported)
        persistPresets()
        return imported
    }

    // MARK: From 1.6

    /// The Mac's "Listen to" mode and the SDI patch, as presets — so the first
    /// launch of this version sounds like the last launch of the previous one.
    private func migrateFrom1_6() {
        let mode = defaults.string(forKey: "alphadcp.monitor.audioMode").flatMap(DCPAudioMonitor.Mode.init(rawValue:))
        let mac = Destination.mac(defaults.string(forKey: "alphadcp.monitor.audioDeviceUID"))
        switch mode {
        case .frontLeftRight?: select(AudioRoutingPreset(builtIn: .frontPair), for: mac)
        case .centre?: select(AudioRoutingPreset(builtIn: .dialogue), for: mac)
        case .soloChannel?:
            let channel = defaults.object(forKey: "alphadcp.monitor.soloChannel") == nil
                ? 3 : defaults.integer(forKey: "alphadcp.monitor.soloChannel")
            var m = AudioRoutingMatrix(outputs: 2, sources: max(16, channel))
            m.setGain(1, output: 0, source: channel - 1)
            m.setGain(1, output: 1, source: channel - 1)
            edit(m, for: mac)
        case .stereoDownmix?, nil: break
        }

        guard defaults.bool(forKey: "alphadcp.monitor.discreteOutput") else { return }
        if let data = defaults.data(forKey: "alphadcp.monitor.outputChannelMapOverride"),
           let map = try? JSONDecoder().decode(DCPOutputChannelMap.self, from: data) {
            var m = AudioRoutingMatrix(outputs: map.outputChannelCount, sources: max(16, map.requiredSourceChannels))
            for slot in 0..<map.outputChannelCount {
                if let source = map.sourceChannel(forOutput: slot) { m.setGain(1, output: slot, source: source - 1) }
            }
            sdiChannels = DCPOutputChannelMap.deckLinkChannelCount(forOutputs: map.outputChannelCount)
            m.resize(outputs: sdiChannels, sources: m.sources)
            edit(m, for: .sdi)
        } else {
            let swap = defaults.bool(forKey: "alphadcp.monitor.swapCentreLFE")
            select(AudioRoutingPreset(builtIn: swap ? .discreteHDMI : .discrete), for: .sdi)
        }
        if let input = Self.decode(DCPChannelLayout.self, defaults, "alphadcp.monitor.inputChannelLayout") {
            packageLayout = input
        }
    }

    // MARK: Storage

    private func persistPresets() { store(userPresets, Key.presets) }
    private func persistAssignments() { store(assignments, Key.assignments) }

    private func store<T: Encodable>(_ value: T?, _ key: String) {
        guard let value, let data = try? JSONEncoder().encode(value) else {
            defaults.removeObject(forKey: key)
            return
        }
        defaults.set(data, forKey: key)
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ defaults: UserDefaults, _ key: String) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
}
