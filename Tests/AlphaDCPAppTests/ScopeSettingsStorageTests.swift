import XCTest
import SwiftUI
import AlphaSubScopes
@testable import AlphaDCPApp

/// #23: the scope settings reach the monitor the strip observes, and are
/// kept between launches without re-running the player on every step.
@MainActor
final class ScopeSettingsStorageTests: XCTestCase {

    private func scratchDefaults() -> UserDefaults {
        let name = "ScopeSettingsStorageTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    /// What the sliders set is what the next launch starts with.
    func testScopeSettingsRoundTrip() throws {
        let defaults = scratchDefaults()
        XCTAssertNil(ScopeSettingsStorage.load(from: defaults), "nothing saved yet")
        var configuration = ScopeMonitor.Configuration()
        configuration.traceBrightness = 1.5
        configuration.graticuleBrightness = 0.2
        ScopeSettingsStorage.save(configuration, to: defaults)
        let loaded = try XCTUnwrap(ScopeSettingsStorage.load(from: defaults))
        XCTAssertEqual(loaded.traceBrightness, 1.5)
        XCTAssertEqual(loaded.graticuleBrightness, 0.2)
    }

    /// A slider step writes the preference once, and an unchanged value not
    /// at all — and the key is the one earlier builds wrote, so settings
    /// survive the update.
    func testScopeSettingsAreWrittenOnlyWhenTheyChange() {
        let name = "ScopeSettingsStorageTests.\(UUID().uuidString)"
        let defaults = CountingDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(ScopeSettingsStorage.key, "dcp.scopeConfiguration")
        var configuration = ScopeMonitor.Configuration()
        configuration.graticuleBrightness = 0.3
        ScopeSettingsStorage.save(configuration, to: defaults)
        ScopeSettingsStorage.save(configuration, to: defaults)
        XCTAssertEqual(defaults.writes, 1)
        configuration.graticuleBrightness = 0.4
        ScopeSettingsStorage.save(configuration, to: defaults)
        XCTAssertEqual(defaults.writes, 2)
    }

    /// A setting moved on the monitor the player owns is what the strip's
    /// instruments are handed: the strip observes the monitor, and the
    /// monitor holds the value the slider wrote.
    func testASliderWriteReachesTheMonitorTheStripObserves() {
        let monitor = ScopeMonitor()
        var published: [Double] = []
        let token = monitor.$configuration.dropFirst().sink { published.append($0.graticuleBrightness) }
        defer { token.cancel() }
        let binding = Binding(get: { monitor.configuration.graticuleBrightness },
                              set: { monitor.configuration.graticuleBrightness = $0 })
        binding.wrappedValue = 0.1
        binding.wrappedValue = 0.9
        XCTAssertEqual(published, [0.1, 0.9], "every step is published, none coalesced away")
        XCTAssertEqual(monitor.configuration.graticuleBrightness, 0.9)
    }
}

/// Counts the writes made to it — the notification UserDefaults posts is
/// also posted for writes elsewhere in the process.
private final class CountingDefaults: UserDefaults {
    private(set) var writes = 0
    override func set(_ value: Any?, forKey defaultName: String) {
        writes += 1
        super.set(value, forKey: defaultName)
    }
}
