import XCTest
import AlphaSubCore
import AlphaSubDCPRead
@testable import AlphaDCPKit

@MainActor
final class DCPAudioRoutingSettingsTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        suite = "routing-test-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() { defaults.removePersistentDomain(forName: suite) }

    func testANewMachineHearsTheStereoFoldEverywhere() {
        let s = DCPAudioRoutingSettings(defaults: defaults)
        XCTAssertEqual(s.selectedPreset(for: .mac(nil)).builtIn, .stereoDownmix)
        XCTAssertEqual(s.selectedPreset(for: .sdi).builtIn, .stereoDownmix)
        XCTAssertEqual(s.sdiChannels, 8)
    }

    func testAnEditIsKeptPerDestinationAndCanBeReverted() {
        let s = DCPAudioRoutingSettings(defaults: defaults)
        var m = s.matrix(for: .sdi, outputs: 8, sourceChannels: 6)
        m.swapOutputs(2, 3)
        s.edit(m, for: .sdi)
        XCTAssertTrue(s.isModified(.sdi))
        XCTAssertFalse(s.isModified(.mac(nil)))
        // Survives a relaunch.
        let again = DCPAudioRoutingSettings(defaults: defaults)
        XCTAssertEqual(again.matrix(for: .sdi, outputs: 8, sourceChannels: 6), m)
        again.revert(.sdi)
        XCTAssertFalse(again.isModified(.sdi))
    }

    func testSavingMakesANamedPresetOtherDestinationsCanUse() {
        let s = DCPAudioRoutingSettings(defaults: defaults)
        var m = AudioRoutingPreset.BuiltIn.discrete.matrix(input: .fiveOne, outputs: 8)
        m.swapOutputs(2, 3)
        let preset = s.saveAsPreset(named: "  Projector room  ", from: m, for: .sdi)
        XCTAssertEqual(preset.name, "Projector room")
        XCTAssertFalse(s.isModified(.sdi))
        s.select(preset, for: .mac("Interface_UID"))
        XCTAssertEqual(s.matrix(for: .mac("Interface_UID"), outputs: 8, sourceChannels: 6), m)
    }

    func testDeletingAPresetNeverChangesWhatARoomHears() {
        let s = DCPAudioRoutingSettings(defaults: defaults)
        let m = AudioRoutingMatrix.direct(outputs: 8, sources: 8)
        let preset = s.saveAsPreset(named: "Room", from: m, for: .sdi)
        s.delete(preset)
        XCTAssertTrue(s.userPresets.isEmpty)
        XCTAssertEqual(s.matrix(for: .sdi, outputs: 8, sourceChannels: 8), m)
    }

    func testImportedNamesDoNotCollide() throws {
        let s = DCPAudioRoutingSettings(defaults: defaults)
        s.saveAsPreset(named: "Room", from: .direct(outputs: 2, sources: 2), for: .sdi)
        let data = try s.exportPresets(s.userPresets)
        let imported = try s.importPresets(from: data)
        XCTAssertEqual(imported.map(\.name), ["Room 2"])
        XCTAssertEqual(s.userPresets.count, 2)
    }

    func testThe16SettingsAreCarriedOver() {
        defaults.set("centre", forKey: "alphadcp.monitor.audioMode")
        defaults.set(true, forKey: "alphadcp.monitor.discreteOutput")
        defaults.set(true, forKey: "alphadcp.monitor.swapCentreLFE")
        let s = DCPAudioRoutingSettings(defaults: defaults)
        XCTAssertEqual(s.selectedPreset(for: .mac(nil)).builtIn, .dialogue)
        XCTAssertEqual(s.selectedPreset(for: .sdi).builtIn, .discreteHDMI)
    }

    func testAHandPatchFrom16BecomesTheSDIRouting() throws {
        var map = DCPOutputChannelMap(identity: 6)
        map.setSource(4, forOutput: 2)
        map.setSource(3, forOutput: 3)
        defaults.set(true, forKey: "alphadcp.monitor.discreteOutput")
        defaults.set(try JSONEncoder().encode(map), forKey: "alphadcp.monitor.outputChannelMapOverride")
        let s = DCPAudioRoutingSettings(defaults: defaults)
        let m = s.matrix(for: .sdi, outputs: 8, sourceChannels: 6)
        XCTAssertEqual(m.gain(output: 2, source: 3), 1)
        XCTAssertEqual(m.gain(output: 3, source: 2), 1)
        XCTAssertEqual(s.sdiChannels, 8)
    }

    func testSDIChannelsAreWhatTheCardTakes() {
        let s = DCPAudioRoutingSettings(defaults: defaults)
        s.sdiChannels = 6
        XCTAssertEqual(s.sdiChannels, 8)
        s.sdiChannels = 12
        XCTAssertEqual(s.sdiChannels, 16)
    }
}
