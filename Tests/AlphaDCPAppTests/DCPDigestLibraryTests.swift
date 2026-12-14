import XCTest
import AlphaSubDCPRead
@testable import AlphaDCPApp

/// The facility's folder of key files as a key source.
final class DCPDigestLibraryTests: XCTestCase {

    private func digest(_ title: String, keyID: UUID) -> Data {
        let bundle = DCPKeyBundle(packageName: title, contentTitle: title,
                                  createdISO8601: "2026-11-17T10:00:00+00:00",
                                  keys: [.init(keyID: keyID, keyHex: "00112233445566778899aabbccddeeff",
                                               cplID: UUID(), assetID: UUID())])
        return Data(bundle.dcpDigXML().utf8)
    }

    func testKeyFilesAreFoundInPerFilmFoldersButNotInsideDCPs() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("keylib-\(UUID().uuidString)")
        addTeardownBlock { try? fm.removeItem(at: root) }
        let exampleFilm = UUID(), quietSea = UUID(), insidePackage = UUID()
        try fm.createDirectory(at: root.appendingPathComponent("ExampleFilm/VF"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("A_QUIET_SEA"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("A_QUIET_SEA/AQUIETSEA_FTR_OV"), withIntermediateDirectories: true)
        try digest("Example Film", keyID: exampleFilm).write(to: root.appendingPathComponent("ExampleFilm/VF/ExampleFilm_FTR.dcpdig"))
        try digest("A Quiet Sea", keyID: quietSea).write(to: root.appendingPathComponent("A_QUIET_SEA/AQuietSea.dcpdig"))
        try Data().write(to: root.appendingPathComponent("A_QUIET_SEA/AQUIETSEA_FTR_OV/ASSETMAP.xml"))
        try digest("Inside", keyID: insidePackage)
            .write(to: root.appendingPathComponent("A_QUIET_SEA/AQUIETSEA_FTR_OV/stray.dcpdig"))
        try Data("not a zip".utf8).write(to: root.appendingPathComponent("KeyManagement-Backup.zip"))

        let index = DCPDigestLibrary.index(of: root)
        XCTAssertEqual(Set(index.map(\.title)), ["Example Film", "A Quiet Sea"], "a DCP folder is not entered")

        let found = DCPDigestLibrary.bundles(covering: [quietSea], in: root)
        XCTAssertEqual(found.map(\.bundle.contentTitle), ["A Quiet Sea"])
        XCTAssertTrue(DCPDigestLibrary.bundles(covering: [UUID()], in: root).isEmpty)
    }

    func testAChangedKeyFileIsReadAgain() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("keylib-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("Film.dcpdig")
        let first = UUID(), second = UUID()
        try digest("Film", keyID: first).write(to: file)
        XCTAssertEqual(DCPDigestLibrary.index(of: root).first?.keyIDs, [first])
        try digest("Film", keyID: second).write(to: file)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: file.path)
        XCTAssertEqual(DCPDigestLibrary.index(of: root).first?.keyIDs, [second])
    }
    // MARK: No backup-folder fallback for new stations (DCP-M2)

    /// In memory: nothing reaches a preferences file.
    private final class MemoryDefaults: DigestLibraryDefaults {
        var values: [String: Any] = [:]
        func string(forKey defaultName: String) -> String? { values[defaultName] as? String }
        func bool(forKey defaultName: String) -> Bool { values[defaultName] as? Bool ?? false }
        func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
    }

    private func scratchDefaults() -> MemoryDefaults { MemoryDefaults() }

    func testAStationThatReliedOnTheBackupFolderKeepsItStated() {
        let defaults = scratchDefaults()
        defaults.set("/Volumes/Cloud/Backups", forKey: DCPDigestLibrary.backupFolderPathKey)
        DCPDigestLibrary.stateInheritedFolder(defaults: defaults)
        XCTAssertEqual(DCPDigestLibrary.folder(in: defaults)?.path, "/Volumes/Cloud/Backups")
    }

    func testANewStationGetsNoKeyFilesFolderFromALaterBackupFolder() {
        let defaults = scratchDefaults()
        DCPDigestLibrary.stateInheritedFolder(defaults: defaults)
        defaults.set("/Volumes/Cloud/Backups", forKey: DCPDigestLibrary.backupFolderPathKey)
        DCPDigestLibrary.stateInheritedFolder(defaults: defaults)
        XCTAssertNil(DCPDigestLibrary.folder(in: defaults))
    }

    func testAChosenFolderIsNeverReplaced() {
        let defaults = scratchDefaults()
        defaults.set("/Keys", forKey: DCPDigestLibrary.folderPathKey)
        defaults.set("/Volumes/Cloud/Backups", forKey: DCPDigestLibrary.backupFolderPathKey)
        DCPDigestLibrary.stateInheritedFolder(defaults: defaults)
        XCTAssertEqual(DCPDigestLibrary.folder(in: defaults)?.path, "/Keys")
    }
}
