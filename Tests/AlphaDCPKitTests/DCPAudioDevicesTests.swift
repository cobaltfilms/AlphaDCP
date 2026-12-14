import XCTest
import CoreAudio
@testable import AlphaDCPKit

// MARK: - Core Audio output enumeration
//
// The failure this guards is not a crash. It is offering the user an
// input-only interface in the output picker: they select it, hear nothing,
// and there is no error anywhere to explain the silence.
//
// These run against whatever hardware the machine has, so they assert
// invariants rather than a fixed list — and they must stay green on a Mac
// with no audio hardware at all (CI), which is why "no devices" is a pass.

final class DCPAudioDevicesTests: XCTestCase {

    func testEnumerationDoesNotCrashAndReturnsSomethingSane() {
        let devices = DCPAudioDevices.outputs()
        // A Mac normally has built-in output; CI may have none. Both are fine.
        for device in devices {
            XCTAssertFalse(device.id.isEmpty, "a device with no UID cannot be stored as a preference")
            XCTAssertFalse(device.name.isEmpty)
        }
    }

    /// The whole point of the filter.
    func testEveryOfferedDeviceHasOutputChannels() {
        for device in DCPAudioDevices.outputs() {
            XCTAssertGreaterThan(device.outputChannels, 0,
                                 "\(device.name) has no output channels — selecting it "
                                   + "would produce silence with no error")
        }
    }

    /// UIDs are the stored identity. Two devices sharing one would make the
    /// picker select the wrong hardware.
    func testDeviceIdentitiesAreUnique() {
        let ids = DCPAudioDevices.outputs().map(\.id)
        XCTAssertEqual(ids.count, Set(ids).count)
    }

    func testAvailabilityAgreesWithTheList() throws {
        guard let first = DCPAudioDevices.outputs().first else {
            throw XCTSkip("no audio output hardware on this machine")
        }
        XCTAssertTrue(DCPAudioDevices.isAvailable(first.id))
    }

    /// A stored preference outlives the interface it names — unplugging must
    /// report "gone" rather than route audio into nothing.
    func testAnUnknownDeviceIsReportedUnavailable() {
        XCTAssertFalse(DCPAudioDevices.isAvailable("not-a-real-device-uid"))
    }

    /// Core Audio hands out IDs that may disappear between calls, and every
    /// property read can fail. A bogus ID must yield nil, not a partial
    /// Device with an empty name.
    func testABogusDeviceIDYieldsNothing() {
        XCTAssertNil(DCPAudioDevices.describe(AudioObjectID(0xFFFF_FFFE)))
        XCTAssertEqual(DCPAudioDevices.outputChannelCount(AudioObjectID(0xFFFF_FFFE)), 0)
        XCTAssertNil(DCPAudioDevices.stringProperty(AudioObjectID(0xFFFF_FFFE),
                                                    kAudioDevicePropertyDeviceUID))
    }

    func testEnumerationIsStableAcrossRepeatedCalls() {
        let first = DCPAudioDevices.outputs().map(\.id)
        let second = DCPAudioDevices.outputs().map(\.id)
        XCTAssertEqual(first, second,
                       "a picker that reshuffles between openings is unusable")
    }
}
