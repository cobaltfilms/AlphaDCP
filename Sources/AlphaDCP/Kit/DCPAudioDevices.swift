import Foundation
import CoreAudio

// MARK: - Core Audio output devices
//
// Enumerating output devices is four chained C calls, each of which can fail,
// and the failure mode that matters is not a crash — it is returning an
// input-only interface that the user then selects and hears nothing from, with
// no error anywhere to explain the silence.
//
// It lives in the Kit rather than inside the preferences view so that
// behaviour can be asserted: that every device offered really has output
// channels, that identities are unique, and that a machine reporting nothing
// yields an empty list rather than a garbage entry.

public enum DCPAudioDevices {

    public struct Device: Identifiable, Hashable, Sendable {
        /// Core Audio device UID — stable across reboots and re-plugs, which
        /// is why it is stored rather than the AudioObjectID (that is a
        /// per-boot handle and would point at a different device tomorrow).
        public let id: String
        public let name: String
        public let outputChannels: Int

        public init(id: String, name: String, outputChannels: Int) {
            self.id = id
            self.name = name
            self.outputChannels = outputChannels
        }
    }

    /// Every device with at least one output channel, in Core Audio's order.
    public static func outputs() -> [Device] {
        deviceIDs().compactMap(describe)
    }

    /// True when `uid` is currently attached. A stored preference can outlive
    /// the interface it names — the caller falls back to the system default
    /// rather than routing to a device that is not there.
    public static func isAvailable(_ uid: String) -> Bool {
        outputs().contains { $0.id == uid }
    }

    // MARK: The C calls

    static func deviceIDs() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)

        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
            size > 0
        else { return [] }

        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr
        else { return [] }
        return ids
    }

    static func describe(_ id: AudioObjectID) -> Device? {
        let channels = outputChannelCount(id)
        guard channels > 0,
              let uid = stringProperty(id, kAudioDevicePropertyDeviceUID),
              let name = stringProperty(id, kAudioObjectPropertyName),
              !uid.isEmpty
        else { return nil }
        return Device(id: uid, name: name, outputChannels: channels)
    }

    /// Sum of the output-scope stream channels. Zero means input-only.
    static func outputChannelCount(_ id: AudioObjectID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)

        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0
        else { return 0 }

        let buffer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { buffer.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, buffer) == noErr
        else { return 0 }

        let list = UnsafeMutableAudioBufferListPointer(
            buffer.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func stringProperty(_ id: AudioObjectID,
                               _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr
        else { return nil }
        return value as String
    }
}
