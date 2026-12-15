import XCTest
@testable import AlphaDCPKit

/// Naming presets on disk: one readable JSON file per list, written whole
/// and atomically, merged by code with what another station wrote since
/// it was read, and an unreachable folder said to be so.
final class NamingPresetsTests: XCTestCase {

    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("NamingPresetsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private let lab = NamingPreset(code: "FAC", description: "Example Mastering Lab")
    private let other = NamingPreset(code: "OTH", description: "Other Lab")

    func testAMissingFileIsAnEmptyListAndAWrittenOneComesBack() throws {
        XCTAssertEqual(try NamingPresets.read(.facility, in: folder), [])
        try NamingPresets.write([lab, other], to: .facility, in: folder, readBefore: [])
        XCTAssertEqual(try NamingPresets.read(.facility, in: folder), [lab, other])
        XCTAssertEqual(try NamingPresets.read(.studio, in: folder), [], "one file per list")
        let text = try String(contentsOf: folder.appendingPathComponent("facilities.json"), encoding: .utf8)
        XCTAssertTrue(text.contains("\"code\" : \"FAC\""), "readable: \(text)")
        XCTAssertTrue(text.contains("\"format\" : 1"))
        XCTAssertEqual(Set(NamingPresetList.allCases.map(\.fileName)).count, 4)
    }

    func testCodesAreTrimmedAndKeptOncePerCode() {
        let cleaned = NamingPresets.cleaned([NamingPreset(code: " fac "), lab, NamingPreset(code: "")])
        XCTAssertEqual(cleaned, [NamingPreset(code: "fac")])
        XCTAssertEqual(NamingPresets.preset("fac", in: [lab]), lab, "a code in any case")
    }

    func testAnUnreachableFolderIsSaid() {
        let gone = folder.appendingPathComponent("unmounted", isDirectory: true)
        XCTAssertThrowsError(try NamingPresets.read(.studio, in: gone)) { error in
            XCTAssertEqual(error as? NamingPresets.PresetError, .unreachable(path: gone.path))
        }
        XCTAssertThrowsError(try NamingPresets.write([lab], to: .studio, in: gone, readBefore: []))
    }

    /// Custom modifiers are written as typed: `AltCut` and `ALTCUT` are two
    /// presets. A facility code is one code in any case.
    func testCustomModifierCodesAreCaseSensitiveAndTheOthersAreNot() throws {
        let both = [NamingPreset(code: "AltCut"), NamingPreset(code: "ALTCUT")]
        try NamingPresets.write(both, to: .customModifier, in: folder, readBefore: [])
        XCTAssertEqual(try NamingPresets.read(.customModifier, in: folder), both)
        try NamingPresets.write([lab, NamingPreset(code: "fac")], to: .facility, in: folder, readBefore: [])
        XCTAssertEqual(try NamingPresets.read(.facility, in: folder), [lab])
        XCTAssertNil(NamingPresets.preset("altcut", in: both, caseSensitive: true))
        XCTAssertEqual(NamingPresets.preset("ALTCUT", in: both, caseSensitive: true), both[1])
    }

    /// A folder under /Volumes whose volume is not mounted is not "no
    /// presets": what is left is an empty directory on the startup disk.
    func testAFolderOnAVolumeThatIsNotMountedIsUnreachable() {
        let folder = URL(fileURLWithPath: "/Volumes/ExampleShare/Presets", isDirectory: true)
        XCTAssertTrue(NamingPresets.isOnMissingVolume(folder, volumeOf: { _ in URL(fileURLWithPath: "/") }),
                      "a stale mount point on the startup disk")
        XCTAssertTrue(NamingPresets.isOnMissingVolume(folder, volumeOf: { _ in nil }))
        XCTAssertFalse(NamingPresets.isOnMissingVolume(folder, volumeOf: {
            _ in URL(fileURLWithPath: "/Volumes/ExampleShare", isDirectory: true) }), "mounted")
        XCTAssertFalse(NamingPresets.isOnMissingVolume(self.folder, volumeOf: { _ in nil }), "not under /Volumes")
    }

    /// A folder this user may not read or write says so — not "can't be
    /// reached".
    func testAPermissionErrorSaysSo() throws {
        let locked = folder.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        XCTAssertThrowsError(try NamingPresets.write([lab], to: .facility, in: locked, readBefore: [])) {
            XCTAssertEqual($0 as? NamingPresets.PresetError, .notPermitted(path: locked.path))
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        XCTAssertThrowsError(try NamingPresets.read(.facility, in: locked)) {
            XCTAssertEqual($0 as? NamingPresets.PresetError, .notPermitted(path: locked.path))
        }
    }

    func testAFileFromANewerVersionIsNotRead() throws {
        try Data(#"{"format": 9, "presets": []}"#.utf8)
            .write(to: folder.appendingPathComponent("studios.json"))
        XCTAssertThrowsError(try NamingPresets.read(.studio, in: folder))
    }

    /// Another station added a preset after this one read the list: this
    /// station's save keeps it rather than writing over it.
    func testAPresetAddedElsewhereSinceTheReadIsKept() throws {
        try NamingPresets.write([lab], to: .facility, in: folder, readBefore: [])
        let read = try NamingPresets.read(.facility, in: folder)
        // Station B adds OTH.
        try NamingPresets.write(read + [other], to: .facility, in: folder, readBefore: read)
        // Station A, from its older read, adds NEW.
        let added = NamingPreset(code: "NEW", description: "New Lab")
        let written = try NamingPresets.write(read + [added], to: .facility, in: folder, readBefore: read)
        XCTAssertEqual(written, [lab, added, other])
        XCTAssertEqual(try NamingPresets.read(.facility, in: folder), written)
    }

    func testTheMergeByCode() {
        let base = [lab, other]
        let labRenamed = NamingPreset(code: "FAC", description: "Renamed Lab")
        // Only they changed FAC: theirs. Only we deleted OTH: gone.
        XCTAssertEqual(NamingPresets.merge(base: base, ours: [lab], theirs: [labRenamed, other]),
                       [labRenamed])
        // Both changed FAC: ours.
        let ourRename = NamingPreset(code: "FAC", description: "Our Name")
        XCTAssertEqual(NamingPresets.merge(base: base, ours: [ourRename, other], theirs: [labRenamed, other]),
                       [ourRename, other])
        // They deleted OTH, we left it: gone. We changed it: kept.
        XCTAssertEqual(NamingPresets.merge(base: base, ours: base, theirs: [lab]), [lab])
        let otherChanged = NamingPreset(code: "OTH", description: "Changed")
        XCTAssertEqual(NamingPresets.merge(base: base, ours: [lab, otherChanged], theirs: [lab]),
                       [lab, otherChanged])
        // We deleted OTH, they changed it: kept.
        XCTAssertEqual(NamingPresets.merge(base: base, ours: [lab], theirs: [lab, otherChanged]),
                       [lab, otherChanged])
        // Our order wins; theirs new after ours.
        let third = NamingPreset(code: "THR")
        XCTAssertEqual(NamingPresets.merge(base: base, ours: [other, lab], theirs: [third, lab, other]),
                       [other, lab, third])
    }
}
